"""The tracer, which starts traces."""

from .._exporter import Exporter
from .._otlp import OtlpClient
from ..errors import OtlpError
from .context import TraceContext
from .errors import TraceError
from .span import Span, SpanKind


struct Tracer(ImplicitlyCopyable):
    """Starts traces, and sends them to a collector or to Grafana Tempo.

    ```mojo
    var tracer = Tracer("checkout")
    with tracer.span("POST /orders", traceparent=request_header) as request:
        with request.child("SELECT stock", kind=.client):
            query_stock()
    ```

    A thread sends the finished spans about once a second, as OTLP over HTTP,
    so your code never waits for it. If they can't be sent, it tries again for
    half a minute and then drops them, and logs that to the standard error.

    Create one for each service. A `Tracer` is a handle: copies share the
    thread, and all of them are safe to use from any thread. When the last copy
    and the last of its spans are gone, it sends what's left, and waits for
    that for up to a second.
    """

    var _exporter: Exporter
    var _sample: Float64

    def __init__(
        out self,
        service: String,
        *,
        endpoint: String = "",
        headers: Dict[String, String] = {},
        sample: Float64 = 1.0,
    ) raises TraceError:
        """Creates a tracer. It doesn't connect until there is a span to send.

        Args:
            service: The name of your service. Use the same one as for its
                `Logger` and its job in Prometheus.
            endpoint: The address of the collector. If it's empty, that's the
                environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else
                `http://localhost:4318`.
            headers: Headers for each request, such as `Authorization`. If
                there are none, they come from the environment variable
                `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
            sample: The share of new traces to record, from 0 to 1. A trace
                that another service started follows that service's choice.

        Raises:
            If the endpoint or a header isn't valid, `sample` isn't from 0 to 1, or the
            thread can't start.
        """
        if not (sample >= 0 and sample <= 1):
            raise TraceError(.invalid_sample, String(sample))
        try:
            var client = OtlpClient(.traces, service, endpoint, headers)
            self._exporter = Exporter(client^, service=service, noun="traces")
        except error:
            raise _trace_error(error)
        self._sample = sample

    def span(
        self,
        name: String,
        *,
        kind: SpanKind = .server,
        traceparent: StringSpan = "",
    ) -> Span:
        """Starts a piece of work that isn't part of another one here, such as
        answering a request.

        Args:
            name: What it does. Put what varies in attributes, to be able to
                compare spans of the same name.
            kind: What it has to do with other services.
            traceparent: The request's `traceparent` header, to continue the
                caller's trace. An empty or invalid one starts a new trace.

        Returns:
            The new span.
        """
        var context = TraceContext(traceparent=traceparent)
        if context._parent == 0:
            context.is_sampled = context._is_below(self._sample)
        return Span(self._exporter, context, name, kind)

    def flush(self, *, timeout: Float64 = 5) -> Bool:
        """Waits until every finished span is sent.

        Call it before `exit()`, which ends the program without giving the
        tracer the time to send them.

        Args:
            timeout: The most seconds to wait.

        Returns:
            Whether they were all sent.
        """
        return self._exporter.flush(timeout)

    def dropped_spans(self) -> Int:
        """Returns how many spans were lost, because they couldn't be sent or
        too many were waiting.

        Returns:
            The number of spans since the tracer was created.
        """
        return self._exporter.dropped()


def _trace_error(error: OtlpError) -> TraceError:
    match error.kind:
        case .invalid_url:
            return TraceError(.invalid_url, error.detail)
        case .invalid_header:
            return TraceError(.invalid_header, error.detail)
        case .no_thread | .invalid_interval:
            return TraceError(.no_thread, error.detail)
