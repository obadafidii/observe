"""The errors of what sends metrics and logs."""


enum OtlpErrorKind(Equatable, ImplicitlyCopyable):
    """Why metrics or logs can't be sent."""

    case invalid_url
    """The address isn't an `http` or `https` URL."""
    case invalid_header
    """A header can't be sent."""
    case invalid_interval
    """The time between sending metrics isn't above 0."""
    case no_thread
    """The system can't start the thread that sends."""


@fieldwise_init
struct OtlpError(Copyable, Equatable, Writable):
    """A `MetricsSender`, or a `Logger` that sends, can't be created."""

    var kind: OtlpErrorKind
    """Why it can't be created."""
    var detail: String
    """The value at fault, or a description of the problem."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error message.

        Args:
            writer: The object to write to.
        """
        match self.kind:
            case .invalid_url:
                writer.write(t"invalid URL for OTLP: {self.detail}")
            case .invalid_header:
                writer.write(t"cannot send OTLP: {self.detail}")
            case .invalid_interval:
                writer.write(t"interval must be above 0, got: {self.detail}")
            case .no_thread:
                writer.write(t"cannot start sending: {self.detail}")
