"""Spans: the timed pieces of work in a trace."""

from std.collections import StringDict
from std.experimental.sync import Mutex
from std.memory import ArcPointer
from std.time import perf_counter_ns

from .._exporter import Exporter
from .._json import write_json_string
from .._sys import unix_clock
from ..value import FieldValue
from .context import TraceContext, _write_hex


comptime _max_each = 128
"""The most events, and the most links, of a span, so that a loop can't use up
the memory. 128 is OpenTelemetry's default:
https://opentelemetry.io/docs/specs/otel/trace/sdk/#span-limits"""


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
        """Returns the number that OTLP uses, from `enum SpanKind`:
        https://github.com/open-telemetry/opentelemetry-proto/blob/v1.9.0/opentelemetry/proto/trace/v1/trace.proto#L153
        """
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
    var events: List[String]
    """As OTLP JSON."""
    var dropped_events: Int
    var links: List[String]
    """As OTLP JSON."""
    var dropped_links: Int
    var error: Optional[String]
    var is_ended: Bool

    def __init__(out self):
        self.attributes = []
        self.events = []
        self.dropped_events = 0
        self.links = []
        self.dropped_links = 0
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

    def event(self, name: String, var **attributes: FieldValue):
        """Records that something happened during the span, and when.

        ```mojo
        span.event("retry", attempt=2, reason="timeout")
        ```

        For work that takes time, use `child()` instead. A span keeps its
        first 128 events. This does nothing once it has ended.

        Args:
            name: What happened. Put what varies in attributes.
            attributes: Details about it.
        """
        if not self._state[].context.is_sampled:
            return
        ref state = self._state[]
        var time = state.start_unix_ns + perf_counter_ns() - state.start_ns
        var progress = state.progress.lock()
        if len(progress[].events) == _max_each:
            progress[].dropped_events += 1
            return
        var json = String(t'{{"timeUnixNano":"{time}","name":')
        write_json_string(json, name)
        _write_attributes(json, attributes)
        json.write("}")
        progress[].events.append(json^)

    def link(self, context: TraceContext, var **attributes: FieldValue):
        """Points to related work that isn't this span's parent, such as the
        request that queued this job.

        A span keeps its first 128 links. This does nothing once it has ended.

        Args:
            context: The `context()` of the other span. If you have its
                `traceparent` header, use the other overload.
            attributes: Details about the relation.
        """
        self._link(context, context._span, attributes)

    def link(self, *, traceparent: String, var **attributes: FieldValue):
        """Points to the work that sent a `traceparent` header, such as with
        each message of a batch.

        ```mojo
        for message in batch:
            span.link(traceparent=message.traceparent)
        ```

        Args:
            traceparent: The header. An empty or invalid one does nothing.
            attributes: Details about the relation.
        """
        var context = TraceContext(traceparent=traceparent)
        # The header's span. There is none if it isn't valid.
        if context._parent != 0:
            self._link(context, context._parent, attributes)

    def _link(
        self,
        context: TraceContext,
        span: UInt64,
        attributes: StringDict[FieldValue],
    ):
        if not self._state[].context.is_sampled:
            return
        var progress = self._state[].progress.lock()
        if len(progress[].links) == _max_each:
            progress[].dropped_links += 1
            return
        var json = String('{"traceId":"', context.trace_id(), '","spanId":"')
        _write_hex(json, span)
        json.write('"')
        _write_attributes(json, attributes)
        json.write("}")
        progress[].links.append(json^)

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


def _write_attributes(mut out: String, attributes: StringDict[FieldValue]):
    if len(attributes) == 0:
        return
    out.write(',"attributes":[')
    var is_first = True
    for entry in attributes.items():
        if not is_first:
            out.write(",")
        is_first = False
        _write_attribute(out, entry.key, entry.value)
    out.write("]")


def _write_attribute(mut out: String, name: String, value: FieldValue):
    out.write('{"key":')
    write_json_string(out, name)
    out.write(',"value":')
    value._write_otlp(out)
    out.write("}")


def _write_list(
    mut out: String, name: StaticString, items: List[String], dropped: Int
):
    """Writes a field with a list of JSON, and how many are missing."""
    if len(items) == 0:
        return
    out.write(',"', name, '":[', ",".join(items), "]")
    if dropped > 0:
        var counter = "droppedEventsCount" if name == "events" else (
            "droppedLinksCount"
        )
        out.write(',"', counter, '":', dropped)


def _to_json(state: _SpanState, progress: _Progress, nanos: Int) -> String:
    """Returns a finished span as OTLP JSON, whose 64-bit integers are
    strings:
    https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding
    """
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
            ref attribute = progress.attributes[i]
            _write_attribute(out, attribute[0], attribute[1])
        out.write("]")
    _write_list(out, "events", progress.events, progress.dropped_events)
    _write_list(out, "links", progress.links, progress.dropped_links)
    if case .some(message) = progress.error:
        # 2 is STATUS_CODE_ERROR:
        # https://github.com/open-telemetry/opentelemetry-proto/blob/v1.9.0/opentelemetry/proto/trace/v1/trace.proto#L323
        out.write(',"status":{"code":2,"message":')
        write_json_string(out, message)
        out.write("}")
    out.write("}")
    return out^
