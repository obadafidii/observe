"""Histograms: measurements counted into buckets."""

from std.atomic import Atomic, Ordering
from std.experimental.sync import Mutex
from std.math import inf
from std.memory import ArcPointer, Pointer

from ._exemplars import make_exemplar
from ._names import Desc
from .._sys import unix_time
from .buckets import _checked_buckets, default_buckets
from .errors import MetricError
from .family import (
    Bucket,
    Exemplar,
    Label,
    Metric,
    MetricFamily,
    MetricType,
)
from .instrument import Instrument, InstrumentOptions
from .registry import RegistryChoice
from .timer import Observer, Timer


struct _HistogramCell(Movable):
    var bounds: List[Float64]
    """The upper bound of each bucket, without `+Inf`. Never changes."""
    var counts: List[UInt64]
    """The measurements in each bucket alone, with `+Inf` last. Only accessed
    atomically, and never resized."""
    var sum: Float64
    """Only accessed atomically."""
    var exemplars: Mutex[List[Optional[Exemplar]]]
    """The latest of each bucket, or empty until there is one."""
    var created: Float64

    def __init__(out self, var bounds: List[Float64]):
        self.counts = List[UInt64](length=len(bounds) + 1, fill=0)
        self.bounds = bounds^
        self.sum = 0
        self.exemplars = Mutex(List[Optional[Exemplar]]())
        self.created = unix_time()

    def bucket_for(self, value: Float64) -> Int:
        """Returns the first bucket whose bound is at least `value`. NaN goes
        to `+Inf`."""
        var low = 0
        var high = len(self.bounds)
        if high <= 32:
            # Faster than a binary search at this size.
            while low < high and not value <= self.bounds[low]:
                low += 1
            return low
        while low < high:
            var mid = (low + high) // 2
            if value <= self.bounds[mid]:
                high = mid
            else:
                low = mid + 1
        return low


struct Histogram(ImplicitlyCopyable, Instrument, Observer):
    """Counts measurements into buckets, such as request latency.

    A `Histogram` is a handle: copies update the same buckets, and all of them
    are safe to use from any thread.

    `_count` always equals the `+Inf` bucket, because a scrape derives both
    from the same reads. `_sum` is read separately, so a scrape can miss
    measurements that are still being recorded.
    """

    comptime type = MetricType.histogram
    """The type of the metric family."""
    comptime reserved_label: StaticString = "le"
    """A label name that this type sets itself, or `""`."""

    var _desc: ArcPointer[Desc]
    var _cell: ArcPointer[_HistogramCell]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        var buckets: List[Float64] = default_buckets(),
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates an empty histogram and registers it.

        Args:
            name: The metric name, which should end in the unit.
            help: What the metric measures.
            buckets: The upper bound of each bucket, in increasing order.
                `+Inf` is always added.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered, or the buckets don't
            increase.
        """
        self = Self._create(
            ArcPointer(Desc(name, help, namespace, subsystem)),
            classic_options(buckets^),
        )
        registry.register(self)

    @doc_hidden
    def __init__(
        out self, *, _desc: ArcPointer[Desc], var _bounds: List[Float64]
    ):
        self._desc = _desc
        self._cell = ArcPointer(_HistogramCell(_bounds^))

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        return Self(_desc=desc, _bounds=options.buckets.copy())

    def observe(self, value: Float64):
        """Records a measurement.

        Args:
            value: The measurement.
        """
        ref cell = self._cell[]
        var bucket = cell.bucket_for(value)
        _ = Atomic[Float64].fetch_add[ordering=Ordering.relaxed](
            Pointer(to=cell.sum), value
        )
        _ = Atomic[UInt64].fetch_add[ordering=Ordering.relaxed](
            Pointer(to=cell.counts[bucket]), UInt64(1)
        )

    def observe(
        self, value: Float64, *, exemplar: List[Label]
    ) raises MetricError:
        """Records a measurement, and keeps it as its bucket's exemplar.

        Args:
            value: The measurement.
            exemplar: What the exemplar points to, such as
                `[Label("trace_id", id)]`.

        Raises:
            If a label name is invalid or repeated, or the labels are longer
            than 128 characters.
        """
        var checked = make_exemplar(exemplar, value)
        self.observe(value)
        ref cell = self._cell[]
        var locked = cell.exemplars.lock()
        if len(locked[]) == 0:
            locked[].resize(len(cell.counts), None)
        locked[][cell.bucket_for(value)] = checked^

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
        var total = UInt64(0)
        for i in range(len(self._cell[].counts)):
            total += self._bucket(i)
        return total

    def sum(self) -> Float64:
        """Returns the sum of the measurements.

        Returns:
            The sum.
        """
        return Atomic[Float64].load[ordering=Ordering.relaxed](
            Pointer(to=self._cell[].sum)
        )

    def _bucket(self, i: Int) -> UInt64:
        return Atomic[UInt64].load[ordering=Ordering.relaxed](
            Pointer(to=self._cell[].counts[i])
        )

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        return [name, name + "_bucket", name + "_sum", name + "_count"]

    def _metric(self, var labels: List[Label]) -> Metric:
        ref cell = self._cell[]
        var exemplars = cell.exemplars.lock()
        var metric = Metric(labels^, self.sum())
        metric.buckets.reserve(len(cell.counts))
        var total = UInt64(0)
        for i in range(len(cell.counts)):
            total += self._bucket(i)
            var is_last = i == len(cell.bounds)
            metric.buckets.append(
                Bucket(
                    inf[.float64]() if is_last else cell.bounds[i],
                    total,
                    exemplars[][i].copy() if len(exemplars[]) > 0 else None,
                )
            )
        metric.count = total
        metric.created = cell.created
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
        family.metrics.append(self._metric(List[Label]()))
        return [family^]


@doc_hidden
def classic_options(
    var buckets: List[Float64],
) raises MetricError -> InstrumentOptions:
    """Checks the buckets of a classic histogram."""
    var options = InstrumentOptions()
    options.buckets = _checked_buckets(buckets^)
    return options^
