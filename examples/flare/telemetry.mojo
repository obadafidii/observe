"""Connects `observe` to flare: one wrapper that measures, traces and logs a
route.

Copy this file into your service. `observe` itself doesn't depend on flare.
"""

from std.time import perf_counter_ns

from flare.http import Handler, Request, Response
from observe import CounterVec, Gauge, HistogramVec, Logger, Span, Tracer


comptime RouteHandler = def(Request, Span) raises thin -> Response
"""A flare handler that also gets the request's span, to add steps to it."""


struct Telemetry(Copyable):
    """The metrics, logs and traces of a flare server.

    Create one. Its copies share everything, and flare's worker threads can
    all use them.
    """

    var requests: CounterVec["method", "route", "status"]
    var latency: HistogramVec["method", "route"]
    var in_flight: Gauge
    var log: Logger
    var tracer: Tracer

    def __init__(out self, service: String) raises:
        """Creates the metrics, and starts the thread that sends the spans.

        Args:
            service: The name of your service, and of its job in Prometheus.

        Raises:
            If the metrics already exist, or the tracer can't start.
        """
        self.requests = CounterVec["method", "route", "status"](
            "http_requests_total", "Requests served."
        )
        self.latency = HistogramVec["method", "route"](
            "http_request_duration_seconds", "How long requests take."
        )
        self.in_flight = Gauge("http_requests_in_flight", "Requests running.")
        self.log = Logger(service)
        self.tracer = Tracer(service)

    def route(self, pattern: String, handler: RouteHandler) -> Observed:
        """Wraps the handler of a route.

        Args:
            pattern: The route, such as `/users/:id`. It's a label, so don't
                pass the path of a request: each user would get a time series.
            handler: The handler.

        Returns:
            The handler to register with flare's `Router`.
        """
        return Observed(self.copy(), pattern, handler)


@fieldwise_init
struct Observed(Copyable, Handler):
    """A flare handler that measures, traces and logs each request."""

    var telemetry: Telemetry
    var pattern: String
    var handler: RouteHandler

    def serve(self, req: Request) raises -> Response:
        """Answers a request.

        Args:
            req: The request.

        Returns:
            The handler's response.

        Raises:
            What the handler raises, for flare to answer with a 500.
        """
        ref telemetry = self.telemetry
        var method = _known_method(req.method)
        # An empty header starts a new trace.
        var span = telemetry.tracer.span(
            String(t"{method} {self.pattern}"),
            traceparent=req.headers.get("traceparent"),
        )
        span.set("http.request.method", method)
        span.set("http.route", self.pattern)

        var start = perf_counter_ns()
        var response: Response
        try:
            with telemetry.in_flight.track_in_progress():
                response = self.handler(req, span)
        except error:
            self._finish(span, method, 500, start, error=String(error))
            raise error^
        self._finish(span, method, response.status, start)
        return response^

    def _finish(
        self,
        span: Span,
        method: String,
        status: Int,
        start: Int,
        *,
        error: String = "",
    ) raises:
        ref telemetry = self.telemetry
        var seconds = Float64(perf_counter_ns() - start) / 1e9
        var trace = span.context()

        span.set("http.response.status_code", status)
        if status >= 500:
            span.fail(error)
        span.end()

        telemetry.requests.labels(method, self.pattern, status).inc()
        telemetry.latency.labels(method, self.pattern).observe(
            seconds, exemplar=trace.exemplar()
        )

        var log = telemetry.log.with_trace(trace).with_fields(
            method=method, route=self.pattern, status=status, seconds=seconds
        )
        if status >= 500:
            log.error("request failed", error=error)
        else:
            log.info("request served")


def _known_method(method: String) -> String:
    """Returns the method, or `_OTHER` for one that a client made up.

    Otherwise anyone could create time series without end.
    """
    match method:
        case "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE" | "OPTIONS":
            return method
        case _:
            return "_OTHER"
