"""Metrics with labels."""

from std.experimental.sync import Mutex
from std.memory import ArcPointer

from ._names import Desc, is_valid_label_name
from .buckets import default_buckets
from .counter import Counter
from .errors import MetricError
from .family import Label, MetricFamily
from .gauge import Gauge
from .histogram import Histogram, classic_options
from .instrument import Instrument, InstrumentOptions
from .native_histogram import NativeHistogram, native_options
from .registry import Collector, RegistryChoice
from .summary import Summary


struct _Child[M: Instrument](Copyable):
    var values: List[String]
    var metric: Self.M

    def __init__(out self, var values: List[String], var metric: Self.M):
        self.values = values^
        self.metric = metric^


def _key(values: List[String]) -> String:
    """Joins label values into a key, unique for a fixed number of values."""
    var key = String()
    for value in values:
        key.write(value)
    # The lengths tell apart values that join to the same text, such as
    # ("ab", "c") and ("a", "bc").
    for value in values:
        key.write(",", value.byte_length())
    return key^


def _precedes(a: List[String], b: List[String]) -> Bool:
    """Orders two lists of label values of the same length."""
    for i in range(len(a)):
        if a[i] != b[i]:
            return a[i] < b[i]
    return False


def _labels_are_valid[*names: StaticString]() -> Bool:
    comptime for i in range(len(names)):
        if not is_valid_label_name(names[i]):
            return False
        comptime for j in range(i):
            if names[i] == names[j]:
                return False
    return True


def _labels_avoid[reserved: StaticString, *names: StaticString]() -> Bool:
    comptime for i in range(len(names)):
        if names[i] == reserved:
            return False
    return True


struct MetricVec[M: Instrument, *label_names: StaticString](
    Collector, ImplicitlyCopyable
):
    """A metric split by labels, with one child metric per set of values.

    Use it through `CounterVec`, `GaugeVec`, `HistogramVec`,
    `NativeHistogramVec` and `SummaryVec`. The label names are parameters, so an invalid name or the wrong number of
    values is a compile-time error:

    ```mojo
    var requests = CounterVec["method", "status"](
        "http_requests_total", "Requests served."
    )
    requests.labels("GET", 200).inc()
    requests.labels("GET").inc()  # error: wrong number of label values
    ```

    A `MetricVec` is a handle: copies share the same children, and all of them
    are safe to use from any thread.

    Every new set of values adds a time series that lives until it is removed,
    so don't use unbounded values such as user IDs.

    Parameters:
        M: The type of the children.
        label_names: The label names.
    """

    var _desc: ArcPointer[Desc]
    var _options: ArcPointer[InstrumentOptions]
    var _children: ArcPointer[Mutex[Dict[String, _Child[Self.M]]]]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates a metric without children and registers it.

        Args:
            name: The metric name.
            help: What the metric measures.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered.
        """
        var options = InstrumentOptions()
        options.buckets = default_buckets()
        self = Self(
            _desc=Desc(name, help, namespace, subsystem), _options=options^
        )
        registry.register(self)

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        var buckets: List[Float64],
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError where Self.M == Histogram:
        """Creates a histogram without children and registers it.

        Args:
            name: The metric name.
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
        self = Self(
            _desc=Desc(name, help, namespace, subsystem),
            _options=classic_options(buckets^),
        )
        registry.register(self)

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        bucket_factor: Float64,
        max_buckets: Int = 160,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError where Self.M == NativeHistogram:
        """Creates a native histogram without children and registers it.

        Args:
            name: The metric name.
            help: What the metric measures.
            bucket_factor: The most that each bucket's bound can exceed the
                one before.
            max_buckets: How many buckets each child keeps.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered, `bucket_factor`
            isn't above 1 or `max_buckets` isn't positive.
        """
        self = Self(
            _desc=Desc(name, help, namespace, subsystem),
            _options=native_options(bucket_factor, max_buckets),
        )
        registry.register(self)

    @doc_hidden
    def __init__(out self, *, var _desc: Desc, var _options: InstrumentOptions):
        comptime assert (
            len(Self.label_names) > 0
        ), "a metric without labels doesn't need a Vec"
        comptime assert _labels_are_valid[*Self.label_names](), (
            "label names must be unique, match [a-zA-Z_][a-zA-Z0-9_]* and not"
            " start with __"
        )
        comptime assert _labels_avoid[
            Self.M.reserved_label, *Self.label_names
        ](), "'le' is reserved in histograms, and 'quantile' in summaries"
        self._desc = ArcPointer(_desc^)
        self._options = ArcPointer(_options^)
        self._children = ArcPointer(
            init_with=lambda () -> Mutex[Dict[String, _Child[Self.M]]]: Mutex(
                Dict[String, _Child[Self.M]]()
            )
        )

    def labels[*Ts: Writable](self, *values: *Ts) -> Self.M:
        """Returns the child for a set of label values, creating it at 0 if
        it's new.

        This takes a lock. In a hot path, keep the child it returns.

        Parameters:
            Ts: The types of the values.

        Args:
            values: One value for each label name, in the same order. Each
                can be any `Writable`, such as an `Int` status code.

        Returns:
            A handle to the child.
        """
        comptime assert len(Ts) == len(
            Self.label_names
        ), "wrong number of label values"
        # Build the key without allocating each value, since the child usually
        # exists. This must match `_key()`.
        var key = String()
        var lengths = Array[Int, len(Ts)](fill=0)
        comptime for i in range(len(Ts)):
            var start = key.byte_length()
            key.write(values[i])
            lengths[i] = key.byte_length() - start
        comptime for i in range(len(Ts)):
            key.write(",", lengths[i])

        var locked = self._children[].lock()
        try:
            return locked[][key].metric.copy()
        except:
            pass  # It's new.
        var strings = List[String](capacity=len(Ts))
        comptime for i in range(len(Ts)):
            strings.append(String(values[i]))
        var metric = Self.M._create(self._desc, self._options[])
        locked[][key^] = _Child(strings^, metric.copy())
        return metric^

    def labels_from(
        self, var values: List[String]
    ) raises MetricError -> Self.M:
        """Returns the child for label values whose number is only known at
        run time.

        Args:
            values: One value for each label name, in the same order.

        Returns:
            A handle to the child.

        Raises:
            If there isn't one value for each label name.
        """
        if len(values) != len(Self.label_names):
            raise MetricError(
                .wrong_label_count,
                String(t"expected {len(Self.label_names)}, got {len(values)}"),
            )
        return self._get_or_create(values^)

    def _get_or_create(self, var values: List[String]) -> Self.M:
        var key = _key(values)
        var locked = self._children[].lock()
        try:
            return locked[][key].metric.copy()
        except:
            pass  # It's new.
        var metric = Self.M._create(self._desc, self._options[])
        locked[][key^] = _Child(values^, metric.copy())
        return metric^

    def remove[*Ts: Writable](self, *values: *Ts) -> Bool:
        """Removes the child for a set of label values.

        Handles to it keep working, but it's no longer exported.

        Parameters:
            Ts: The types of the values.

        Args:
            values: One value for each label name, in the same order.

        Returns:
            Whether there was such a child.
        """
        comptime assert len(Ts) == len(
            Self.label_names
        ), "wrong number of label values"
        var strings = List[String](capacity=len(Ts))
        comptime for i in range(len(Ts)):
            strings.append(String(values[i]))
        var key = _key(strings)
        var locked = self._children[].lock()
        if key not in locked[]:
            return False
        try:
            _ = locked[].pop(key)
        except:
            pass
        return True

    def clear(self):
        """Removes every child."""
        var locked = self._children[].lock()
        locked[].clear()

    def describe(self) -> List[String]:
        """Returns every sample name this can produce.

        Returns:
            The names, without duplicates.
        """
        return Self.M._sample_names(self._desc[].name)

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            One family, with a metric for each time series.
        """
        # Copy the handles out, so that encoding doesn't hold up `labels()`.
        var children = List[_Child[Self.M]]()
        var locked = self._children[].lock()
        for child in locked[].values():
            children.append(child.copy())
        _ = locked^
        sort(
            children,
            lambda (a: _Child[Self.M], b: _Child[Self.M]) -> Bool: (
                _precedes(a.values, b.values)
            ),
        )

        var family = MetricFamily(
            self._desc[].name, self._desc[].help, Self.M.type
        )
        family.is_native = Self.M.is_native
        comptime for i in range(len(Self.label_names)):
            family.label_names.append(Self.label_names[i])
        for child in children:
            var labels = List[Label](capacity=len(Self.label_names) + 1)
            comptime for i in range(len(Self.label_names)):
                labels.append(Label(Self.label_names[i], child.values[i]))
            family.metrics.append(child.metric._metric(labels^))
        return [family^]


comptime CounterVec[*names: StaticString] = MetricVec[Counter, *names]
"""A `Counter` split by labels.

Parameters:
    names: The label names.
"""
comptime GaugeVec[*names: StaticString] = MetricVec[Gauge, *names]
"""A `Gauge` split by labels.

Parameters:
    names: The label names.
"""
comptime HistogramVec[*names: StaticString] = MetricVec[Histogram, *names]
"""A `Histogram` split by labels.

Parameters:
    names: The label names.
"""
comptime SummaryVec[*names: StaticString] = MetricVec[Summary, *names]
"""A `Summary` split by labels.

Parameters:
    names: The label names.
"""
comptime NativeHistogramVec[*names: StaticString] = MetricVec[
    NativeHistogram, *names
]
"""A `NativeHistogram` split by labels.

Parameters:
    names: The label names.
"""
