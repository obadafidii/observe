"""Gauges: values that go up and down."""

from std.atomic import Atomic, Ordering
from std.memory import ArcPointer

from ._names import Desc
from .._sys import unix_time
from .errors import MetricError
from .family import Label, Metric, MetricFamily, MetricType
from .instrument import Instrument, InstrumentOptions
from .registry import Collector, RegistryChoice
from .timer import Observer, Timer


struct _GaugeCell(not Movable):
    var value: Atomic[Float64]

    def __init__(out self):
        self.value = Atomic[Float64](0)


struct Gauge(ImplicitlyCopyable, Instrument, Observer):
    """A value that goes up and down, such as queue depth.

    A `Gauge` is a handle: copies update the same value, and all of them are
    safe to use from any thread.
    """

    comptime type = MetricType.gauge
    """The type of the metric family."""
    comptime reserved_label: StaticString = ""
    """A label name that this type sets itself, or `""`."""

    var _desc: ArcPointer[Desc]
    var _cell: ArcPointer[_GaugeCell]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates a gauge at 0 and registers it.

        Args:
            name: The metric name.
            help: What the metric measures.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered.
        """
        self = Self._create(
            ArcPointer(Desc(name, help, namespace, subsystem)),
            InstrumentOptions(),
        )
        registry.register(self)

    @doc_hidden
    def __init__(out self, *, _desc: ArcPointer[Desc]):
        self._desc = _desc
        self._cell = ArcPointer(init_with=lambda () -> _GaugeCell: _GaugeCell())

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        return Self(_desc=desc)

    def set(self, value: Float64):
        """Sets the value.

        Args:
            value: The new value.
        """
        self._cell[].value.store[ordering=Ordering.relaxed](value)

    def inc(self, amount: Float64 = 1):
        """Adds `amount`.

        Args:
            amount: How much to add.
        """
        _ = self._cell[].value.fetch_add[ordering=Ordering.relaxed](amount)

    def dec(self, amount: Float64 = 1):
        """Subtracts `amount`.

        Args:
            amount: How much to subtract.
        """
        _ = self._cell[].value.fetch_add[ordering=Ordering.relaxed](-amount)

    def set_to_current_time(self):
        """Sets the value to the current Unix time in seconds."""
        self.set(unix_time())

    def value(self) -> Float64:
        """Returns the current value.

        Returns:
            The value.
        """
        return self._cell[].value.load[ordering=Ordering.relaxed]()

    def observe(self, value: Float64):
        """Sets the value, so that a `Timer` can record into a gauge.

        Args:
            value: The new value.
        """
        self.set(value)

    def time(self) -> Timer[Self]:
        """Returns a context manager that sets this gauge to the seconds its
        block takes.

        Returns:
            The context manager.
        """
        return Timer(self)

    def track_in_progress(self) -> InProgress:
        """Returns a context manager that adds 1 while its block runs.

        Returns:
            The context manager.
        """
        return InProgress(self)

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        return [name]

    def _metric(self, var labels: List[Label]) -> Metric:
        return Metric(labels^, self.value())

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


struct InProgress(Movable):
    """Counts the blocks that are running. See `Gauge.track_in_progress()`."""

    var _gauge: Gauge

    @doc_hidden
    def __init__(out self, gauge: Gauge):
        self._gauge = gauge

    def __enter__(self):
        """Adds 1."""
        self._gauge.inc()

    def __exit__(self):
        """Subtracts 1, whether or not the block raised."""
        self._gauge.dec()


struct GaugeFunc[read: def() thin -> Float64](Collector, ImplicitlyCopyable):
    """A gauge whose value comes from calling `read` on each scrape.

    Parameters:
        read: Returns the current value. It runs on the thread that handles
            the scrape.
    """

    var _desc: ArcPointer[Desc]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates the gauge and registers it.

        Args:
            name: The metric name.
            help: What the metric measures.
            namespace: A prefix for the name, such as the application.
            subsystem: A second prefix, such as the component.
            registry: Where to register it, or `.none` for nowhere.

        Raises:
            If the name is invalid or already registered.
        """
        self._desc = ArcPointer(Desc(name, help, namespace, subsystem))
        registry.register(self)

    def describe(self) -> List[String]:
        """Returns every sample name this can produce.

        Returns:
            The names, without duplicates.
        """
        return [self._desc[].name]

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            One family, with a metric for each time series.
        """
        var family = MetricFamily(self._desc[].name, self._desc[].help, .gauge)
        family.add(Self.read())
        return [family^]
