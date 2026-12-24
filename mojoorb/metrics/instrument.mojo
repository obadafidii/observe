"""What the labelled metrics need from their children."""

from std.memory import ArcPointer

from ._names import Desc
from .family import Label, Metric, MetricType
from .registry import Collector


struct InstrumentOptions(Copyable):
    """The settings that every child of a labelled metric shares."""

    var buckets: List[Float64]
    """The bucket bounds of a classic histogram."""
    var schema: Int
    """The starting resolution of a native histogram."""
    var max_buckets: Int
    """The bucket limit of a native histogram."""

    def __init__(out self):
        """Creates the default settings."""
        self.buckets = List[Float64]()
        self.schema = 3
        self.max_buckets = 160


trait Instrument(Collector):
    """A metric that can be a labelled child of a `MetricVec`."""

    comptime type: MetricType
    """The type of the metric family."""
    comptime reserved_label: StaticString
    """A label name that this type sets itself, or `""`."""

    comptime is_native = False
    """Whether this is a native histogram."""

    @staticmethod
    def _create(desc: ArcPointer[Desc], options: InstrumentOptions) -> Self:
        """Creates an empty child."""
        ...

    @staticmethod
    def _sample_names(name: String) -> List[String]:
        """Returns the sample names of a metric called `name`."""
        ...

    def _metric(self, var labels: List[Label]) -> Metric:
        """Returns the current state, with `labels`."""
        ...
