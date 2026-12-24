"""The errors that tracing raises."""


enum TraceErrorKind(Equatable, ImplicitlyCopyable):
    """Why a tracer can't be created."""

    case invalid_url
    """The address isn't an `http` or `https` URL."""
    case invalid_header
    """A header can't be sent."""
    case invalid_sample
    """The share of traces to record isn't from 0 to 1."""
    case no_thread
    """The system can't start the thread that sends the spans."""


@fieldwise_init
struct TraceError(Copyable, Equatable, Writable):
    """A tracer can't be created."""

    var kind: TraceErrorKind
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
                writer.write(t"invalid URL for traces: {self.detail}")
            case .invalid_header:
                writer.write(t"cannot send traces: {self.detail}")
            case .invalid_sample:
                writer.write(t"sample must be from 0 to 1, got: {self.detail}")
            case .no_thread:
                writer.write(t"cannot start sending traces: {self.detail}")
