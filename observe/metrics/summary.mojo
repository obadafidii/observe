"""Summaries: the count and sum of measurements."""

from std.atomic import Atomic, Ordering
from std.memory import ArcPointer

from ._names import Desc
from .._sys import unix_time
from .errors import MetricError
from .family import Label, Metric, MetricFamily, MetricType
from .instrument import Instrument, InstrumentOptions
from .registry import RegistryChoice
from .timer import Observer, Timer


struct _SummaryCell(not Movable):
    var count: Atomic[UInt64]
    var sum: Atomic[Float64]
    var created: Float64

    def __init__(out self):
        self.count = Atomic[UInt64](0)
        self.sum = Atomic[Float64](0)
        self.created = unix_time()


struct Summary(ImplicitlyCopyable, Instrument, Observer):
    """The count and sum of measurements, which give their average rate.

    It does not calculate quantiles, because those can't be aggregated across
    instances. Use a `Histogram` for them.

    A `Summary` is a handle: copies update the same values, and all of them
    are safe to use from any thread.
    """

    comptime type = MetricType.summary
    """The type of the metric family."""
    comptime reserved_label: StaticString = "quantile"
    """A label name that this type sets itself, or `""`."""

    var _desc: ArcPointer[Desc]
    var _cell: ArcPointer[_SummaryCell]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates an empty summary and registers it.

        Args:
            name: The metric name, which should end in the unit.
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
        self._cell = ArcPointer(
            init_with=lambda () -> _SummaryCell: _SummaryCell()
        )

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        return Self(_desc=desc)

    def observe(self, value: Float64):
        """Records a measurement.

        Args:
            value: The measurement.
        """
        _ = self._cell[].sum.fetch_add[ordering=Ordering.relaxed](value)
        _ = self._cell[].count.fetch_add[ordering=Ordering.relaxed](1)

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
        return self._cell[].count.load[ordering=Ordering.relaxed]()

    def sum(self) -> Float64:
        """Returns the sum of the measurements.

        Returns:
            The sum.
        """
        return self._cell[].sum.load[ordering=Ordering.relaxed]()

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        return [name, name + "_sum", name + "_count"]

    def _metric(self, var labels: List[Label]) -> Metric:
        var metric = Metric(labels^, self.sum())
        metric.count = self.count()
        metric.created = self._cell[].created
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
