# Traces

Where the time went inside a request, across services.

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

## Reference

### `Tracer`

Starts traces, and sends them to a collector or to Grafana Tempo.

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

#### `Tracer()`

```mojo
Tracer(
    service: String,
    *,
    endpoint: String = "",
    headers: Dict[String, String] = {},
    sample: Float64 = 1,
)
```

Creates a tracer. It doesn't connect until there is a span to send.

- `service`: The name of your service. Use the same one as for its `Logger` and its job in Prometheus.
- `endpoint`: The address of the collector. If it's empty, that's the environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else `http://localhost:4318`.
- `headers`: Headers for each request, such as `Authorization`. If there are none, they come from the environment variable `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
- `sample`: The share of new traces to record, from 0 to 1. A trace that another service started follows that service's choice.

**Raises:** if the endpoint or a header isn't valid, `sample` isn't from 0 to 1, or the
thread can't start.

#### `span()`

```mojo
span(
    name: String,
    *,
    kind: SpanKind = .server,
    traceparent: StringSpan = "",
) -> Span
```

Starts a piece of work that isn't part of another one here, such as answering a request.

- `name`: What it does. Put what varies in attributes, to be able to compare spans of the same name.
- `kind`: What it has to do with other services.
- `traceparent`: The request's `traceparent` header, to continue the caller's trace. An empty or invalid one starts a new trace.

**Returns:** the new span.

#### `flush()`

```mojo
flush(*, timeout: Float64 = 5) -> Bool
```

Waits until every finished span is sent.

Call it before `exit()`, which ends the program without giving the
tracer the time to send them.

- `timeout`: The most seconds to wait.

**Returns:** whether they were all sent.

#### `dropped_spans()`

```mojo
dropped_spans() -> Int
```

Returns how many spans were lost, because they couldn't be sent or too many were waiting.

### `Span`

A timed piece of work, such as answering a request or running a query.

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

#### `context()`

```mojo
context() -> TraceContext
```

Returns the span's IDs, for logs, exemplars and other services.

#### `child()`

```mojo
child(name: String, *, kind: SpanKind = .internal) -> Self
```

Starts a step inside this one.

- `name`: What the step does. Put what varies in attributes, to be able to compare spans of the same name.
- `kind`: What it has to do with other services.

**Returns:** the new span.

#### `set()`

```mojo
set(name: String, value: FieldValue)
```

Sets an attribute, which you can search for. It does nothing once the span has ended.

- `name`: The attribute's name, such as `http.request.method`.
- `value`: Its value.

#### `event()`

```mojo
event(name: String, *, var **attributes: FieldValue)
```

Records that something happened during the span, and when.

```mojo
span.event("retry", attempt=2, reason="timeout")
```

For work that takes time, use `child()` instead. A span keeps its
first 128 events. This does nothing once it has ended.

- `name`: What happened. Put what varies in attributes.
- `**attributes`: Details about it.

#### `link()`

```mojo
link(context: TraceContext, *, var **attributes: FieldValue)
```

Points to related work that isn't this span's parent, such as the request that queued this job.

A span keeps its first 128 links. This does nothing once it has ended.

- `context`: The `context()` of the other span. If you have its `traceparent` header, use the other overload.
- `**attributes`: Details about the relation.

```mojo
link(*, traceparent: String, var **attributes: FieldValue)
```

Points to the work that sent a `traceparent` header, such as with each message of a batch.

```mojo
for message in batch:
    span.link(traceparent=message.traceparent)
```

- `traceparent`: The header. An empty or invalid one does nothing.
- `**attributes`: Details about the relation.

#### `fail()`

```mojo
fail(message: String)
```

Marks the span as failed. A `with` block does this by itself when it raises.

- `message`: What went wrong.

#### `end()`

```mojo
end()
```

Ends the span, and queues it to be sent. Ending it again does nothing.

### `SpanKind`

What a span's work has to do with other services.

- `.internal`: Work inside this service.
- `.server`: Answering a request.
- `.client`: Waiting for another service, such as a database.
- `.producer`: Sending a message to a queue.
- `.consumer`: Handling a message from a queue.

### `TraceContext`

The trace that a piece of work belongs to, such as one request.

Give the same one to your logs and exemplars, to get from a slow request
to its logs:

```mojo
var trace = TraceContext(traceparent=request_header)
log.with_trace(trace).info("order placed")
latency.observe(seconds, exemplar=trace.exemplar())
```

It reads and writes the W3C `traceparent` header, so the ID can follow a
request through services in other languages. To record how long the work
took too, get one from a `Span`.

Fields:

- `is_sampled`: Whether to ask the services that this one calls to record the trace.

#### `TraceContext()`

```mojo
TraceContext(*, is_sampled: Bool = True)
```

Starts a new trace.

- `is_sampled`: Whether to ask the services that this one calls to record the trace.

```mojo
TraceContext(*, traceparent: StringSpan)
```

Continues the caller's trace, or starts one if there is none.

- `traceparent`: The request's `traceparent` header. An empty or invalid one starts a new trace, as the W3C asks.

#### `child()`

```mojo
child() -> Self
```

Returns a context for a step of this work.

#### `trace_id()`

```mojo
trace_id() -> String
```

Returns the ID that everything in the trace shares.

#### `span_id()`

```mojo
span_id() -> String
```

Returns the ID of this piece of work.

#### `traceparent()`

```mojo
traceparent() -> String
```

Returns the header to send with requests to other services.

#### `exemplar()`

```mojo
exemplar() -> List[Label]
```

Returns the labels of an exemplar that links to this trace.

### `TraceError`

A tracer can't be created.

Fields:

- `kind`: Why it can't be created.
- `detail`: The value at fault, or a description of the problem.

### `TraceErrorKind`

Why a tracer can't be created.

- `.invalid_url`: The address isn't an `http` or `https` URL.
- `.invalid_header`: A header can't be sent.
- `.invalid_sample`: The share of traces to record isn't from 0 to 1.
- `.no_thread`: The system can't start the thread that sends the spans.

---

Generated from the code by [generate.py](generate.py). To change this page, change the docstrings and run it again.
