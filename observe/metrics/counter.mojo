"""Counters: values that only go up."""

from std.atomic import Atomic, Ordering
from std.experimental.sync import Mutex
from std.memory import ArcPointer

from ._exemplars import make_exemplar
from ._names import Desc
from .._sys import unix_time
from .errors import MetricError
from .family import Exemplar, Label, Metric, MetricFamily, MetricType
from .instrument import Instrument, InstrumentOptions
from .registry import RegistryChoice


struct _CounterCell(not Movable):
    # Whole increments go to `whole`, which takes a single atomic add. A
    # floating-point add is a compare-and-swap loop on most CPUs, and slows
    # down much more when threads contend.
    var whole: Atomic[UInt64]
    var fraction: Atomic[Float64]
    var exemplar: Mutex[Optional[Exemplar]]
    var created: Float64

    def __init__(out self):
        self.whole = Atomic[UInt64](0)
        self.fraction = Atomic[Float64](0)
        self.exemplar = Mutex(Optional[Exemplar](None))
        self.created = unix_time()


struct Counter(ImplicitlyCopyable, Instrument):
    """A value that only goes up, such as requests served.

    A `Counter` is a handle: copies update the same value, and all of them are
    safe to use from any thread.
    """

    comptime type = MetricType.counter
    """The type of the metric family."""
    comptime reserved_label: StaticString = ""
    """A label name that this type sets itself, or `""`."""

    var _desc: ArcPointer[Desc]
    var _cell: ArcPointer[_CounterCell]

    def __init__(
        out self,
        name: String,
        help: String,
        *,
        namespace: String = "",
        subsystem: String = "",
        registry: RegistryChoice = .default,
    ) raises MetricError:
        """Creates a counter at 0 and registers it.

        Args:
            name: The metric name, which by convention ends in `_total`.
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
            init_with=lambda () -> _CounterCell: _CounterCell()
        )

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        return Self(_desc=desc)

    def inc(self):
        """Adds 1."""
        _ = self._cell[].whole.fetch_add[ordering=Ordering.relaxed](1)

    def inc(self, amount: Float64) raises MetricError:
        """Adds `amount`.

        Args:
            amount: How much to add.

        Raises:
            If `amount` is negative or NaN.
        """
        if not amount >= 0:
            raise MetricError(.decreased_counter, String(amount))
        # Above 2**53, adding to `whole` could wrap a UInt64.
        if amount < 9007199254740992.0:
            var whole = UInt64(amount)
            if Float64(whole) == amount:
                _ = self._cell[].whole.fetch_add[ordering=Ordering.relaxed](
                    whole
                )
                return
        _ = self._cell[].fraction.fetch_add[ordering=Ordering.relaxed](amount)

    def inc(self, amount: Float64, *, exemplar: List[Label]) raises MetricError:
        """Adds `amount`, and keeps it as this counter's exemplar.

        Args:
            amount: How much to add.
            exemplar: What the exemplar points to, such as
                `[Label("trace_id", id)]`.

        Raises:
            If `amount` is negative or NaN, a label name is invalid or
            repeated, or the labels are longer than 128 characters.
        """
        var checked = make_exemplar(exemplar, amount)
        self.inc(amount)
        var locked = self._cell[].exemplar.lock()
        locked[] = checked^

    def value(self) -> Float64:
        """Returns the current value.

        Returns:
            The value.
        """
        return self._cell[].fraction.load[
            ordering=Ordering.relaxed
        ]() + Float64(self._cell[].whole.load[ordering=Ordering.relaxed]())

    def count_exceptions(self) -> ExceptionCounter:
        """Returns a context manager that adds 1 if its block raises.

        The error still propagates.

        Returns:
            The context manager.
        """
        return ExceptionCounter(self)

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        # OpenMetrics names the family without `_total`, so nothing else can
        # use that name.
        if name.endswith("_total"):
            return [name, String(name.removesuffix("_total"))]
        return [name, name + "_total"]

    def _metric(self, var labels: List[Label]) -> Metric:
        var metric = Metric(labels^, self.value())
        metric.created = self._cell[].created
        var locked = self._cell[].exemplar.lock()
        metric.exemplar = locked[].copy()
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


struct ExceptionCounter(Movable):
    """Counts the blocks that raise. See `Counter.count_exceptions()`."""

    var _counter: Counter

    @doc_hidden
    def __init__(out self, counter: Counter):
        self._counter = counter

    def __enter__(self):
        """Starts watching for errors."""
        pass

    def __exit__(self):
        """Counts nothing, since the block didn't raise."""
        pass

    def __exit__(self, error: Error) -> Bool:
        """Counts an error.

        Args:
            error: What the block raised.

        Returns:
            False, so that the error propagates.
        """
        self._counter.inc()
        return False
