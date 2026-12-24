"""Spans: the timed pieces of work in a trace."""

from std.experimental.sync import Mutex
from std.memory import ArcPointer
from std.time import perf_counter_ns

from .._exporter import Exporter
from .._json import write_json_string
from .._sys import unix_clock
from ..value import FieldValue
from .context import TraceContext, _write_hex


enum SpanKind(Equatable, ImplicitlyCopyable):
    """What a span's work has to do with other services."""

    case internal
    """Work inside this service."""
    case server
    """Answering a request."""
    case client
    """Waiting for another service, such as a database."""
    case producer
    """Sending a message to a queue."""
    case consumer
    """Handling a message from a queue."""

    def _number(self) -> Int:
        """Returns the number that OTLP uses."""
        match self:
            case .internal:
                return 1
            case .server:
                return 2
            case .client:
                return 3
            case .producer:
                return 4
            case .consumer:
                return 5


struct _Progress(Movable):
    """The parts of a span that change until it ends."""

    var attributes: List[Tuple[String, FieldValue]]
    var error: Optional[String]
    var is_ended: Bool

    def __init__(out self):
        self.attributes = []
        self.error = None
        self.is_ended = False


struct _SpanState(Movable):
    var exporter: Exporter
    var context: TraceContext
    var name: String
    var kind: SpanKind
    var start_unix_ns: Int
    var start_ns: Int
    """On the monotonic clock, which doesn't jump."""
    var progress: Mutex[_Progress]

    def __init__(
        out self,
        exporter: Exporter,
        context: TraceContext,
        name: String,
        kind: SpanKind,
    ):
        self.exporter = exporter
        self.context = context
        self.name = name
        self.kind = kind
        var seconds, nanos = unix_clock()
        self.start_unix_ns = seconds * 1_000_000_000 + nanos
        self.start_ns = perf_counter_ns()
        self.progress = Mutex(_Progress())


struct Span(ImplicitlyCopyable):
    """A timed piece of work, such as answering a request or running a query.

    Get the first one from a `Tracer`, and the steps inside it from `child()`.
    A `with` block ends it, and marks it as failed if the block raises:

    ```mojo
    with tracer.span("POST /orders", kind=.server) as request:
        with request.child("SELECT stock", kind=.client):
            query_stock()
        request.set("order.id", 42)
    ```

    Without a `with` block, call `end()`: a span that doesn't end is never
    sent. A `Span` is a handle: copies refer to the same span, and all of them
    are safe to use from any thread.
    """

    var _state: ArcPointer[_SpanState]

    @doc_hidden
    def __init__(
        out self,
        exporter: Exporter,
        context: TraceContext,
        name: String,
        kind: SpanKind,
    ):
        self._state = ArcPointer(_SpanState(exporter, context, name, kind))

    def context(self) -> TraceContext:
        """Returns the span's IDs, for logs, exemplars and other services.

        Returns:
            The context.
        """
        return self._state[].context

    def child(self, name: String, *, kind: SpanKind = .internal) -> Span:
        """Starts a step inside this one.

        Args:
            name: What the step does. Put what varies in attributes, to be
                able to compare spans of the same name.
            kind: What it has to do with other services.

        Returns:
            The new span.
        """
        return Span(
            self._state[].exporter, self._state[].context.child(), name, kind
        )

    def set(self, name: String, value: FieldValue):
        """Sets an attribute, which you can search for. It does nothing once
        the span has ended.

        Args:
            name: The attribute's name, such as `http.request.method`.
            value: Its value.
        """
        if not self._state[].context.is_sampled:
            return
        var progress = self._state[].progress.lock()
        for i in range(len(progress[].attributes)):
            if progress[].attributes[i][0] == name:
                progress[].attributes[i] = (name, value.copy())
                return
        progress[].attributes.append((name, value.copy()))

    def fail(self, message: String):
        """Marks the span as failed. A `with` block does this by itself when it
        raises.

        Args:
            message: What went wrong.
        """
        var progress = self._state[].progress.lock()
        progress[].error = message

    def end(self):
        """Ends the span, and queues it to be sent. Ending it again does
        nothing."""
        var nanos = perf_counter_ns() - self._state[].start_ns
        var progress = self._state[].progress.lock()
        if progress[].is_ended:
            return
        progress[].is_ended = True
        if not self._state[].context.is_sampled:
            return
        var json = _to_json(self._state[], progress[], nanos)
        _ = progress^
        self._state[].exporter.add(json^)

    def __enter__(self) -> Self:
        """Returns the span, for `with ... as`.

        Returns:
            A handle to this span.
        """
        return self

    def __exit__(self):
        """Ends the span."""
        self.end()

    def __exit__(self, error: Error) -> Bool:
        """Marks the span as failed, and ends it.

        Args:
            error: What the block raised.

        Returns:
            False, so that the error propagates.
        """
        self.fail(String(error))
        self.end()
        return False


def _to_json(state: _SpanState, progress: _Progress, nanos: Int) -> String:
    """Returns a finished span as OTLP JSON, whose 64-bit integers are
    strings."""
    var out = String(capacity_bytes=512)
    out.write('{"traceId":"', state.context.trace_id())
    out.write('","spanId":"', state.context.span_id())
    if state.context._parent != 0:
        out.write('","parentSpanId":"')
        _write_hex(out, state.context._parent)
    out.write('","name":')
    write_json_string(out, state.name)
    out.write(',"kind":', state.kind._number())
    out.write(',"startTimeUnixNano":"', state.start_unix_ns)
    out.write('","endTimeUnixNano":"', state.start_unix_ns + nanos, '"')
    if len(progress.attributes) > 0:
        out.write(',"attributes":[')
        for i in range(len(progress.attributes)):
            if i > 0:
                out.write(",")
            out.write('{"key":')
            write_json_string(out, progress.attributes[i][0])
            out.write(',"value":')
            progress.attributes[i][1]._write_otlp(out)
            out.write("}")
        out.write("]")
    if case .some(message) = progress.error:
        out.write(',"status":{"code":2,"message":')  # STATUS_CODE_ERROR
        write_json_string(out, message)
        out.write("}")
    out.write("}")
    return out^
