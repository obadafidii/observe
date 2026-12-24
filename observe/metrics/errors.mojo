"""The errors that this library raises."""


enum MetricErrorKind(Equatable, ImplicitlyCopyable):
    """What was wrong with a metric."""

    case invalid_name
    """A metric name doesn't match `[a-zA-Z_:][a-zA-Z0-9_:]*`."""
    case already_registered
    """Another collector in the registry already uses the name."""
    case decreased_counter
    """A counter was given a negative or NaN amount."""
    case invalid_buckets
    """A histogram's bucket settings can't be used."""
    case wrong_label_count
    """The number of label values isn't the number of label names."""
    case invalid_exemplar
    """An exemplar's labels are invalid, repeated or too long."""


@fieldwise_init
struct MetricError(Copyable, Equatable, Writable):
    """A metric was created or used in a way that isn't valid."""

    var kind: MetricErrorKind
    """What was wrong."""
    var detail: String
    """The name or value at fault, or a description of the problem."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error message.

        Args:
            writer: The object to write to.
        """
        match self.kind:
            case .invalid_name:
                writer.write(t"invalid metric name: '{self.detail}'")
            case .already_registered:
                writer.write(t"metric already registered: '{self.detail}'")
            case .decreased_counter:
                writer.write(t"counters can only go up, got: {self.detail}")
            case .invalid_buckets:
                writer.write(t"invalid histogram buckets: {self.detail}")
            case .wrong_label_count:
                writer.write(t"wrong number of label values: {self.detail}")
            case .invalid_exemplar:
                writer.write(t"invalid exemplar: {self.detail}")


enum PushErrorKind(Equatable, ImplicitlyCopyable):
    """Why a push to a Pushgateway failed."""

    case invalid_url
    """The address isn't an `http` or `https` URL."""
    case invalid_header
    """A header can't be sent."""
    case invalid_grouping
    """A grouping label is invalid, repeated or already on a metric."""
    case connection
    """The Pushgateway can't be reached, or the connection broke."""
    case rejected
    """The Pushgateway answered with an error status."""


@fieldwise_init
struct PushError(Copyable, Equatable, Writable):
    """A push to a Pushgateway failed."""

    var kind: PushErrorKind
    """Why it failed."""
    var detail: String
    """The value at fault, or a description of the problem."""
    var status: Int
    """The HTTP status of a rejected push, or 0."""

    def __init__(out self, kind: PushErrorKind, var detail: String):
        """Creates an error without an HTTP status.

        Args:
            kind: Why the push failed.
            detail: The value at fault, or a description of the problem.
        """
        self.kind = kind
        self.detail = detail^
        self.status = 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error message.

        Args:
            writer: The object to write to.
        """
        match self.kind:
            case .invalid_url:
                writer.write(t"invalid Pushgateway URL: {self.detail}")
            case .invalid_header:
                writer.write(t"cannot push: {self.detail}")
            case .invalid_grouping:
                writer.write(t"invalid Pushgateway group: {self.detail}")
            case .connection:
                writer.write(t"cannot reach the Pushgateway: {self.detail}")
            case .rejected:
                writer.write(
                    t"the Pushgateway answered {self.status}: {self.detail}"
                )
