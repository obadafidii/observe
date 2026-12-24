"""Traces: where the time went inside a request, across services.

A trace shows where the time went inside one request, even across services.
It's made of spans, which are timed pieces of work:

```mojo
from observe import Tracer

var tracer = Tracer("checkout")

with tracer.span("POST /orders", traceparent=request_header) as request:
    with request.child("SELECT stock", kind=.client):
        query_stock()
    request.set("order.id", 42)
```

- A `with` block ends its span, and marks it as failed if the block raises.
  Without one, call `end()`: a span that doesn't end is never sent.
- `span.event("retry", attempt=2)` records a moment inside a span.
  `span.link(traceparent=header)` points to related work that isn't the span's
  parent, such as the requests whose messages a job handles together.
- `traceparent` is the W3C header that carries a trace between services, in any
  language. Send `request.context().traceparent()` with your own requests.
- A thread sends the spans about once a second, as OTLP over HTTP, to Grafana
  Tempo or any OpenTelemetry collector. The address is `endpoint=`, or else the
  variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else `http://localhost:4318`.
- When the collector is down, your code doesn't wait. The tracer logs a warning
  to the standard error, tries again for half a minute, and then drops the
  spans. `dropped_spans()` counts them.
- `sample=0.1` records a tenth of the traces that start here.
- The spans that are left are sent when the last copy of the tracer goes away,
  such as at the end of `main`. Call `flush()` first if you end the program
  with `exit()`.

## Hosted services

Grafana Cloud and others take OTLP over `https`, with a header that says who
you are:

```mojo
var tracer = Tracer(
    "checkout",
    endpoint="https://otlp.example.com/otlp",
    headers={"Authorization": "Basic " + getenv("OTLP_TOKEN")},
)
```

Or set `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_EXPORTER_OTLP_HEADERS`, which
these services often show ready to copy, and write only `Tracer("checkout")`.

- `https` needs OpenSSL 3, which comes with the `observe` package. If you copy
  your program to another machine, that needs it too, along with the root
  certificates (`ca-certificates` on Linux).
- The server's certificate is always checked. To trust one of your own, name
  its file in the environment variable `SSL_CERT_FILE`.

## From a dashboard to a request

Give the trace to the logs and to an exemplar too:

```mojo
var trace = request.context()
log.with_trace(trace).info("order placed", order_id=42)
latency.labels("POST").observe(seconds, exemplar=trace.exemplar())
```

The dots on a dashboard then lead to the trace and the logs of a request, and
those lead to each other. That takes the links in
[datasources.yml](../examples/grafana/provisioning/datasources/datasources.yml),
on your Prometheus, Loki and Tempo data sources.

To connect only logs and metrics, without recording spans, use a
`TraceContext(traceparent=request_header)` in place of `request.context()`.
"""

from .context import TraceContext
from .errors import TraceError, TraceErrorKind
from .span import Span, SpanKind
from .tracer import Tracer
