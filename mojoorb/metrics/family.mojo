"""The data that collectors produce on each scrape."""


enum MetricType(Equatable, ImplicitlyCopyable, Writable):
    """The type of a metric family."""

    case counter
    """A value that only goes up."""
    case gauge
    """A value that goes up and down."""
    case histogram
    """Measurements counted into buckets."""
    case summary
    """The count and sum of measurements."""
    case untyped
    """A value whose type isn't known."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name that the text formats use.

        Args:
            writer: The object to write to.
        """
        match self:
            case .counter:
                writer.write("counter")
            case .gauge:
                writer.write("gauge")
            case .histogram:
                writer.write("histogram")
            case .summary:
                writer.write("summary")
            case .untyped:
                writer.write("untyped")


@fieldwise_init
struct Label(Copyable):
    """A label name and its value."""

    var name: String
    """The label's name."""
    var value: String
    """The label's value."""


@fieldwise_init
struct Exemplar(Copyable):
    """One measurement kept as an example, usually with the ID of its trace."""

    var labels: List[Label]
    """What it points to, such as a trace ID."""
    var value: Float64
    """The measurement."""
    var timestamp: Float64
    """When it was recorded, as Unix time in seconds."""


@fieldwise_init
struct Bucket(Copyable):
    """A classic histogram bucket."""

    var bound: Float64
    """The upper bound, inclusive."""
    var count: UInt64
    """The measurements up to `bound`, including those in lower buckets."""
    var exemplar: Optional[Exemplar]
    """The bucket's latest exemplar."""


@fieldwise_init
struct NativeBucket(Copyable):
    """A native histogram bucket, which ends at `2 ** (index * 2 ** -schema)`.
    """

    var index: Int
    """The bucket's position. It can be negative."""
    var count: UInt64
    """The measurements in this bucket alone."""


struct NativeBuckets(Copyable):
    """The buckets of a native histogram, sorted by index."""

    var schema: Int
    """The resolution, from -4 to 8. Each step up halves the bucket width."""
    var zero_threshold: Float64
    """The width of the zero bucket on each side of 0."""
    var zero_count: UInt64
    """The measurements within `zero_threshold` of 0."""
    var positive: List[NativeBucket]
    """The buckets for values above 0."""
    var negative: List[NativeBucket]
    """The buckets for values below 0, indexed by their magnitude."""
    var exemplars: List[Exemplar]
    """The latest exemplars."""

    def __init__(out self, schema: Int, zero_threshold: Float64):
        """Creates an empty set of buckets.

        Args:
            schema: The resolution, from -4 to 8.
            zero_threshold: The width of the zero bucket on each side of 0.
        """
        self.schema = schema
        self.zero_threshold = zero_threshold
        self.zero_count = 0
        self.positive = List[NativeBucket]()
        self.negative = List[NativeBucket]()
        self.exemplars = List[Exemplar]()


struct Metric(Copyable):
    """The state of one time series, or of one histogram or summary."""

    var labels: List[Label]
    """The labels that tell this apart from the family's other metrics."""
    var value: Float64
    """The value, or the sum for a histogram or summary."""
    var count: UInt64
    """The number of measurements, for a histogram or summary."""
    var buckets: List[Bucket]
    """The classic buckets of a histogram, which end with `+Inf`."""
    var native: Optional[NativeBuckets]
    """The buckets of a native histogram."""
    var exemplar: Optional[Exemplar]
    """The latest exemplar, for a counter."""
    var created: Optional[Float64]
    """When counting started, as Unix time in seconds."""

    def __init__(out self, var labels: List[Label], value: Float64):
        """Creates a metric with only a value.

        Args:
            labels: The labels.
            value: The value, or the sum for a histogram or summary.
        """
        self.labels = labels^
        self.value = value
        self.count = 0
        self.buckets = List[Bucket]()
        self.native = None
        self.exemplar = None
        self.created = None


struct MetricFamily(Copyable):
    """All the metrics with one name.

    Custom collectors build these:

    ```mojo
    var family = MetricFamily("queue_depth", "Jobs waiting.", .gauge)
    family.add(12, [Label("queue", "email")])
    ```
    """

    var name: String
    """The metric name."""
    var help: String
    """What the metric measures."""
    var type: MetricType
    """The type of every metric in the family."""
    var metrics: List[Metric]
    """The metrics, which differ in their labels."""
    var label_names: List[String]
    """The labels that every metric has, known even before there are any."""
    var is_native: Bool
    """Whether this is a native histogram."""

    def __init__(out self, name: String, help: String, type: MetricType):
        """Creates a family without metrics.

        Args:
            name: The metric name.
            help: What the metric measures.
            type: The type of every metric in the family.
        """
        self.name = name
        self.help = help
        self.type = type
        self.metrics = List[Metric]()
        self.label_names = List[String]()
        self.is_native = False

    def add(mut self, value: Float64):
        """Adds a value without labels.

        Args:
            value: The value.
        """
        self.metrics.append(Metric(List[Label](), value))

    def add(mut self, value: Float64, var labels: List[Label]):
        """Adds a value with labels.

        Args:
            value: The value.
            labels: The labels.
        """
        if len(self.metrics) == 0 and len(self.label_names) == 0:
            for label in labels:
                self.label_names.append(label.name)
        self.metrics.append(Metric(labels^, value))
