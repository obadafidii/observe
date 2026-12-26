"""Native histograms: exponential buckets that don't need choosing."""

from std.builtin.globals import global_constant
from std.experimental.sync import Mutex
from std.math import floor, inf, isinf, isnan, log2
from std.memory import ArcPointer, bitcast

from ._exemplars import make_exemplar
from ._names import Desc
from ._native_bounds import native_bounds
from .._sys import unix_time
from .errors import MetricError
from .family import (
    Bucket,
    Exemplar,
    Label,
    Metric,
    MetricFamily,
    MetricType,
    NativeBucket,
    NativeBuckets,
)
from .instrument import Instrument, InstrumentOptions
from .registry import RegistryChoice
from .timer import Observer, Timer

comptime _min_schema = -4
comptime _max_schema = 8
comptime _max_exemplars = 10
comptime _zero_threshold = 2.938735877055719e-39
"""2 ** -128, which other clients default to."""


def _schema_for(factor: Float64) raises MetricError -> Int:
    """Returns the coarsest schema whose buckets grow by at most `factor`."""
    if not factor > 1:
        raise MetricError(
            .invalid_buckets, String(t"bucket_factor {factor} isn't above 1")
        )
    if isinf(factor):
        return _min_schema
    var schema = -Int(floor(log2(log2(factor))))
    return max(_min_schema, min(_max_schema, schema))


def _split(value: Float64) -> Tuple[Float64, Int]:
    """Splits a positive finite value into a fraction from 0.5 up to 1, and a
    power of two."""
    var bits = bitcast[DType.uint64](value)
    var shift = 0
    if bits >> 52 == 0:  # Subnormal.
        bits = bitcast[DType.uint64](value * 18014398509481984.0)  # 2 ** 54
        shift = 54
    var exponent = Int(bits >> 52) - 1022 - shift
    bits = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x3FE0_0000_0000_0000
    return (bitcast[DType.float64](bits), exponent)


struct _NativeState(Movable):
    var count: UInt64
    var sum: Float64
    var zero_count: UInt64
    var positive: Dict[Int, UInt64]
    var negative: Dict[Int, UInt64]
    var schema: Int
    var max_buckets: Int
    var exemplars: List[Exemplar]
    var next_exemplar: Int

    def __init__(out self, schema: Int, max_buckets: Int):
        self.count = 0
        self.sum = 0
        self.zero_count = 0
        self.positive = Dict[Int, UInt64]()
        self.negative = Dict[Int, UInt64]()
        self.schema = schema
        self.max_buckets = max_buckets
        self.exemplars = List[Exemplar]()
        self.next_exemplar = 0

    def index_of(self, magnitude: Float64) -> Int:
        """Returns the index of the bucket for a positive value."""
        # Infinity goes in the bucket after the largest finite value.
        var is_inf = isinf(magnitude)
        var finite = Float64.max_finite if is_inf else magnitude
        var fraction, exponent = _split(finite)
        var index: Int
        if self.schema > 0:
            # Find the first bound that is at least `fraction`.
            ref bounds = global_constant[native_bounds]()
            var size = 1 << self.schema
            var stride = 256 >> self.schema
            var low = 0
            var high = size
            while low < high:
                var mid = (low + high) // 2
                if bounds[mid * stride] >= fraction:
                    high = mid
                else:
                    low = mid + 1
            index = low + (exponent - 1) * size
        else:
            index = exponent - 1 if fraction == 0.5 else exponent
            index = (index + (1 << -self.schema) - 1) >> -self.schema
        return index + 1 if is_inf else index

    def observe(mut self, value: Float64):
        self.count += 1
        self.sum += value
        if isnan(value):
            return
        if abs(value) <= _zero_threshold:
            self.zero_count += 1
            return
        var index = self.index_of(abs(value))
        if value > 0:
            _add(self.positive, index, 1)
        else:
            _add(self.negative, index, 1)
        if (
            len(self.positive) + len(self.negative) > self.max_buckets
            and self.schema > _min_schema
        ):
            self._halve_resolution()

    def _halve_resolution(mut self):
        self.positive = _merged(self.positive)
        self.negative = _merged(self.negative)
        self.schema -= 1

    def add_exemplar(mut self, var exemplar: Exemplar):
        """Keeps an exemplar in place of the oldest."""
        if len(self.exemplars) < _max_exemplars:
            self.exemplars.append(exemplar^)
            return
        self.exemplars[self.next_exemplar] = exemplar^
        self.next_exemplar = (self.next_exemplar + 1) % _max_exemplars


def _add(mut buckets: Dict[Int, UInt64], index: Int, count: UInt64):
    buckets[index] = buckets.get(index, 0) + count


def _merged(buckets: Dict[Int, UInt64]) -> Dict[Int, UInt64]:
    """Merges each pair of neighbouring buckets."""
    var out = Dict[Int, UInt64]()
    for item in buckets.items():
        _add(out, (item.key + 1) >> 1, item.value)
    return out^


def _sorted(buckets: Dict[Int, UInt64]) -> List[NativeBucket]:
    var out = List[NativeBucket](capacity=len(buckets))
    for item in buckets.items():
        out.append(NativeBucket(item.key, item.value))
    sort(
        out,
        lambda (a: NativeBucket, b: NativeBucket) -> Bool: a.index < b.index,
    )
    return out^


struct NativeHistogram(ImplicitlyCopyable, Instrument, Observer):
    """Counts measurements into exponential buckets that are created as they
    are needed.

    Unlike a `Histogram`, you choose a precision and not the buckets, and it
    needs one time series and not one for each bucket.

    Prometheus only stores these with `scrape_native_histograms: true`, and
    then asks for them in protobuf, which `MetricsServer` handles. The text
    formats can't carry the buckets, so there it has only its sum and count.

    It takes a lock for each measurement, so it's slower than a `Histogram`.

    A `NativeHistogram` is a handle: copies update the same buckets, and all
    of them are safe to use from any thread.
    """

    comptime type = MetricType.histogram
    """The type of the metric family."""
    comptime reserved_label: StaticString = "le"
    """A label name that this type sets itself, or `""`."""
    comptime is_native = True
    """Whether this is a native histogram."""

    var _desc: ArcPointer[Desc]
    var _state: ArcPointer[Mutex[_NativeState]]
    var _created: Float64

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        bucket_factor: Float64 = 1.1,
        max_buckets: Int = 160,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates an empty histogram and registers it.

        Args:
            name: The metric name, which should end in the unit.
            help: What the metric measures.
            bucket_factor: The most that each bucket's bound can exceed the
                one before. 1.1 puts quantiles within about 5%.
            max_buckets: How many buckets to keep. Past this, neighbouring
                buckets merge, which halves the precision.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered, `bucket_factor`
            isn't above 1 or `max_buckets` isn't positive.
        """
        self = Self._create(
            ArcPointer(Desc(name, help, namespace, subsystem)),
            native_options(bucket_factor, max_buckets),
        )
        registry.register(self)

    @doc_hidden
    def __init__(
        out self, *, _desc: ArcPointer[Desc], var _state: _NativeState
    ):
        self._desc = _desc
        self._state = ArcPointer(Mutex(_state^))
        self._created = unix_time()

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        return Self(
            _desc=desc,
            _state=_NativeState(options.schema, options.max_buckets),
        )

    def observe(self, value: Float64):
        """Records a measurement.

        Args:
            value: The measurement.
        """
        var locked = self._state[].lock()
        locked[].observe(value)

    def observe(
        self, value: Float64, *, exemplar: List[Label]
    ) raises MetricError:
        """Records a measurement, and keeps it as an exemplar. The latest 10
        are exported.

        Args:
            value: The measurement.
            exemplar: What the exemplar points to, such as
                `[Label("trace_id", id)]`.

        Raises:
            If a label name is invalid or repeated, or the labels are longer
            than 128 characters.
        """
        var checked = make_exemplar(exemplar, value)
        var locked = self._state[].lock()
        locked[].observe(value)
        locked[].add_exemplar(checked^)

    def time(self) -> Timer[Self]:
        """Returns a context manager that records the seconds its block
        takes.

        Returns:
            The context manager.
        """
        return Timer(self)

    def count(self) -> UInt64:
        """Returns how many measurements were recorded.

        Returns:
            The count.
        """
        var locked = self._state[].lock()
        return locked[].count

    def sum(self) -> Float64:
        """Returns the sum of the measurements.

        Returns:
            The sum.
        """
        var locked = self._state[].lock()
        return locked[].sum

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        return [name, name + "_bucket", name + "_sum", name + "_count"]

    def _metric(self, var labels: List[Label]) -> Metric:
        var locked = self._state[].lock()
        ref state = locked[]
        var metric = Metric(labels^, state.sum)
        metric.count = state.count
        metric.buckets = [Bucket(inf[.float64](), state.count, None)]
        var native = NativeBuckets(state.schema, _zero_threshold)
        native.zero_count = state.zero_count
        native.positive = _sorted(state.positive)
        native.negative = _sorted(state.negative)
        native.exemplars = state.exemplars.copy()
        metric.native = native^
        metric.created = self._created
        return metric^

    def describe(self) -> List[String]:
        """Returns every sample name this can produce.

        Returns:
            The names, without duplicates.
        """
        return Self._sample_names(self._desc[].name)

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            One family, with a metric for each time series.
        """
        var family = MetricFamily(
            self._desc[].name, self._desc[].help, Self.type
        )
        family.is_native = True
        family.metrics.append(self._metric(List[Label]()))
        return [family^]


@doc_hidden
def native_options(
    bucket_factor: Float64, max_buckets: Int
) raises MetricError -> InstrumentOptions:
    """Checks the arguments of a native histogram."""
    if max_buckets < 1:
        raise MetricError(
            .invalid_buckets,
            String(t"max_buckets {max_buckets} isn't positive"),
        )
    var options = InstrumentOptions()
    options.schema = _schema_for(bucket_factor)
    options.max_buckets = max_buckets
    return options^
