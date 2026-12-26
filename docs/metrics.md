# Metrics

Count and time what your service does.

```mojo
from observe import CounterVec, HistogramVec, MetricsServer

def main() raises:
    var requests = CounterVec["method", "status"](
        "http_requests_total", "Requests served."
    )
    var latency = HistogramVec["method"](
        "http_request_duration_seconds", "Request latency."
    )
    _ = MetricsServer(port=9100)  # http://localhost:9100/metrics

    while True:
        with latency.labels("GET").time():
            handle_request()
        requests.labels("GET", 200).inc()
```

## Choosing a type

| Use | For | With labels |
| --- | --- | --- |
| `Counter` | what only goes up: requests, errors, bytes sent | `CounterVec` |
| `Gauge` | what goes up and down: queue depth, temperature | `GaugeVec` |
| `Histogram` | durations and sizes, when you know the range | `HistogramVec` |
| `NativeHistogram` | durations and sizes, without choosing buckets | `NativeHistogramVec` |
| `Summary` | only the average of durations and sizes | `SummaryVec` |
| `GaugeFunc[f]` | a value that `f` returns on each scrape | |

- Metrics are handles: copy them freely, and update them from any thread.
  Updates are atomic and take no lock, except in a `NativeHistogram` or with an
  exemplar.
- `labels(...)` takes a lock to find the child. In a hot path, keep the child
  it returns.
- `inc(v)` raises if `v` is negative. `inc()` never raises.
- Pass `buckets=` to a histogram, by hand or from `linear_buckets()` or
  `exponential_buckets()`.

Label names are part of the type, so an invalid name, a reserved one (`le`,
`quantile`) or the wrong number of values doesn't compile.

## Exemplars

An exemplar links a metric to one example of what it measured, usually a
[trace](traces.md):

```mojo
latency.labels("GET").observe(0.12, exemplar=trace.exemplar())
requests.labels("GET", 200).inc(1, exemplar=[Label("order_id", "42")])
```

Each counter and each histogram bucket keeps its latest one, and a native
histogram keeps its latest 10. Prometheus stores them with
`--enable-feature=exemplar-storage`.

## Native histograms

A `NativeHistogram` makes its own exponential buckets, so you choose a
precision and not the buckets:

```mojo
var latency = NativeHistogram("request_duration_seconds", "Latency.", bucket_factor=1.1)
```

Prometheus needs `scrape_native_histograms: true`. Without it, or in the text
formats, you get only the sum and count. When it has more than `max_buckets`,
160 by default, neighbouring buckets merge.

## Formats

`MetricsServer` picks the format from the `Accept` header, as Prometheus
expects:

| | Exemplars | Native histograms |
| --- | --- | --- |
| Prometheus text 0.0.4 | no | no |
| OpenMetrics text 1.0 | yes | no |
| Prometheus protobuf | yes | yes |

For your own HTTP server:

```mojo
var format = Format.negotiate(accept_header)
var body = registry.encode(format)
var content_type = format.content_type()
```

## Send them instead

When Prometheus can't scrape your service, or you already run an OpenTelemetry
collector, a `MetricsSender` sends the same metrics as OTLP over HTTP:

```mojo
with MetricsSender("checkout"):  # to localhost, or OTEL_EXPORTER_OTLP_ENDPOINT
    serve()
```

It sends for as long as the block runs, every 15 seconds by default. All types
arrive whole, with exemplars and native histograms. Names, dashboards and
alerts stay the same: the service's name becomes the `job`, and a random ID
for each process the `instance`.

Prometheus itself takes OTLP too, without a collector. Start it with
`--web.enable-otlp-receiver`, and pass
`endpoint="http://localhost:9090/api/v1/otlp"`.

## Pushgateway

For batch jobs that end before Prometheus could scrape them:

```mojo
var registry = Registry()
var finished = Gauge("backup_last_success_timestamp_seconds", "...", registry=registry)
finished.set_to_current_time()

var pusher = Pusher("http://localhost:9091", job="backup", registry=registry)
pusher.group_by("instance", "db1")
pusher.push()  # or add(), to keep the group's other metrics, or delete()
```

For one behind a login, use an `https` address and `basic_auth()`, or
`set_header()` for a token.

## Registries

Metrics join `default_registry()`, which also exports the standard `process_*`
metrics. Pass `registry=` to use your own `Registry`, or `registry=.none` for
none. `Registry.expose()` returns the text format, for serving from your own
HTTP server.

To export numbers that something else tracks, implement `Collector`:

```mojo
struct Queue(Collector, ImplicitlyCopyable):
    def __init__(out self):
        pass

    def describe(self) -> List[String]:
        return ["queue_depth"]

    def collect(self) -> List[MetricFamily]:
        var family = MetricFamily("queue_depth", "Jobs waiting.", .gauge)
        family.add(12, [Label("queue", "email")])
        return [family^]

default_registry().register(Queue())
```

## Reference

### `Counter`

A value that only goes up, such as requests served.

A `Counter` is a handle: copies update the same value, and all of them are
safe to use from any thread.

#### `Counter()`

```mojo
Counter(
    name: String,
    help: String,
    *,
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates a counter at 0 and registers it.

- `name`: The metric name, which by convention ends in `_total`.
- `help`: What the metric measures.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered.

#### `inc()`

```mojo
inc()
```

Adds 1.

```mojo
inc(amount: Float64)
```

Adds `amount`.

- `amount`: How much to add.

**Raises:** if `amount` is negative or NaN.

```mojo
inc(amount: Float64, *, exemplar: List[Label])
```

Adds `amount`, and keeps it as this counter's exemplar.

- `amount`: How much to add.
- `exemplar`: What the exemplar points to, such as `[Label("trace_id", id)]`.

**Raises:** if `amount` is negative or NaN, a label name is invalid or
repeated, or the labels are longer than 128 characters.

#### `count_exceptions()`

```mojo
count_exceptions() -> ExceptionCounter
```

Returns a context manager that adds 1 if its block raises.

The error still propagates.

### `Gauge`

A value that goes up and down, such as queue depth.

A `Gauge` is a handle: copies update the same value, and all of them are
safe to use from any thread.

#### `Gauge()`

```mojo
Gauge(
    name: String,
    help: String,
    *,
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates a gauge at 0 and registers it.

- `name`: The metric name.
- `help`: What the metric measures.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered.

#### `set()`

```mojo
set(value: Float64)
```

Sets the value.

- `value`: The new value.

#### `inc()`

```mojo
inc(amount: Float64 = 1)
```

Adds `amount`.

- `amount`: How much to add.

#### `dec()`

```mojo
dec(amount: Float64 = 1)
```

Subtracts `amount`.

- `amount`: How much to subtract.

#### `set_to_current_time()`

```mojo
set_to_current_time()
```

Sets the value to the current Unix time in seconds.

#### `time()`

```mojo
time() -> Timer[Self]
```

Returns a context manager that sets this gauge to the seconds its block takes.

#### `track_in_progress()`

```mojo
track_in_progress() -> InProgress
```

Returns a context manager that adds 1 while its block runs.

### `Histogram`

Counts measurements into buckets, such as request latency.

A `Histogram` is a handle: copies update the same buckets, and all of them
are safe to use from any thread.

`_count` always equals the `+Inf` bucket, because a scrape derives both
from the same reads. `_sum` is read separately, so a scrape can miss
measurements that are still being recorded.

#### `Histogram()`

```mojo
Histogram(
    name: String,
    help: String,
    *,
    var buckets: List[Float64] = default_buckets(),
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates an empty histogram and registers it.

- `name`: The metric name, which should end in the unit.
- `help`: What the metric measures.
- `buckets`: The upper bound of each bucket, in increasing order. `+Inf` is always added.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered, or the buckets don't
increase.

#### `observe()`

```mojo
observe(value: Float64)
```

Records a measurement.

- `value`: The measurement.

```mojo
observe(value: Float64, *, exemplar: List[Label])
```

Records a measurement, and keeps it as its bucket's exemplar.

- `value`: The measurement.
- `exemplar`: What the exemplar points to, such as `[Label("trace_id", id)]`.

**Raises:** if a label name is invalid or repeated, or the labels are longer
than 128 characters.

#### `time()`

```mojo
time() -> Timer[Self]
```

Returns a context manager that records the seconds its block takes.

### `NativeHistogram`

Counts measurements into exponential buckets that are created as they are needed.

Unlike a `Histogram`, you choose a precision and not the buckets, and it
needs one time series and not one for each bucket.

Prometheus only stores these with `scrape_native_histograms: true`, and
then asks for them in protobuf, which `MetricsServer` handles. The text
formats can't carry the buckets, so there it has only its sum and count.

It takes a lock for each measurement, so it's slower than a `Histogram`.

A `NativeHistogram` is a handle: copies update the same buckets, and all
of them are safe to use from any thread.

#### `NativeHistogram()`

```mojo
NativeHistogram(
    name: String,
    help: String,
    *,
    bucket_factor: Float64 = 1.1000000000000001,
    max_buckets: Int = Int(160),
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates an empty histogram and registers it.

- `name`: The metric name, which should end in the unit.
- `help`: What the metric measures.
- `bucket_factor`: The most that each bucket's bound can exceed the one before. 1.1 puts quantiles within about 5%.
- `max_buckets`: How many buckets to keep. Past this, neighbouring buckets merge, which halves the precision.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered, `bucket_factor`
isn't above 1 or `max_buckets` isn't positive.

#### `observe()`

```mojo
observe(value: Float64)
```

Records a measurement.

- `value`: The measurement.

```mojo
observe(value: Float64, *, exemplar: List[Label])
```

Records a measurement, and keeps it as an exemplar. The latest 10 are exported.

- `value`: The measurement.
- `exemplar`: What the exemplar points to, such as `[Label("trace_id", id)]`.

**Raises:** if a label name is invalid or repeated, or the labels are longer
than 128 characters.

#### `time()`

```mojo
time() -> Timer[Self]
```

Returns a context manager that records the seconds its block takes.

### `Summary`

The count and sum of measurements, which give their average rate.

It does not calculate quantiles, because those can't be aggregated across
instances. Use a `Histogram` for them.

A `Summary` is a handle: copies update the same values, and all of them
are safe to use from any thread.

#### `Summary()`

```mojo
Summary(
    name: String,
    help: String,
    *,
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates an empty summary and registers it.

- `name`: The metric name, which should end in the unit.
- `help`: What the metric measures.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered.

#### `observe()`

```mojo
observe(value: Float64)
```

Records a measurement.

- `value`: The measurement.

#### `time()`

```mojo
time() -> Timer[Self]
```

Returns a context manager that records the seconds its block takes.

### `GaugeFunc`

A gauge whose value comes from calling `read` on each scrape.

#### `GaugeFunc()`

```mojo
GaugeFunc(
    name: String,
    help: String,
    *,
    namespace: String = "",
    subsystem: String = "",
    registry: RegistryChoice = .default,
)
```

Creates the gauge and registers it.

- `name`: The metric name.
- `help`: What the metric measures.
- `namespace`: A prefix for the name, such as the application.
- `subsystem`: A second prefix, such as the component.
- `registry`: Where to register it, or `.none` for nowhere.

**Raises:** if the name is invalid or already registered.

### `MetricVec`

A metric split by labels, with one child metric per set of values.

Use it through `CounterVec`, `GaugeVec`, `HistogramVec`,
`NativeHistogramVec` and `SummaryVec`. The label names are parameters, so an invalid name or the wrong number of
values is a compile-time error:

```mojo
var requests = CounterVec["method", "status"](
    "http_requests_total", "Requests served."
)
requests.labels("GET", 200).inc()
requests.labels("GET").inc()  # error: wrong number of label values
```

A `MetricVec` is a handle: copies share the same children, and all of them
are safe to use from any thread.

Every new set of values adds a time series that lives until it is removed,
so don't use unbounded values such as user IDs.

Each of these takes the same arguments as the type that it splits, such as `buckets=` for a `HistogramVec`:

- `CounterVec`: A `Counter` split by labels.
- `GaugeVec`: A `Gauge` split by labels.
- `HistogramVec`: A `Histogram` split by labels.
- `SummaryVec`: A `Summary` split by labels.
- `NativeHistogramVec`: A `NativeHistogram` split by labels.

#### `labels()`

```mojo
labels[*Ts: Writable](*values: *Ts.values) -> M
```

Returns the child for a set of label values, creating it at 0 if it's new.

This takes a lock. In a hot path, keep the child it returns.

- `*Ts`: The types of the values.
- `*values`: One value for each label name, in the same order. Each can be any `Writable`, such as an `Int` status code.

#### `remove()`

```mojo
remove[*Ts: Writable](*values: *Ts.values) -> Bool
```

Removes the child for a set of label values.

Handles to it keep working, but it's no longer exported.

- `*Ts`: The types of the values.
- `*values`: One value for each label name, in the same order.

**Returns:** whether there was such a child.

#### `clear()`

```mojo
clear()
```

Removes every child.

### `linear_buckets()`

```mojo
linear_buckets(start: Float64, width: Float64, count: Int) -> List[Float64]
```

Returns `count` buckets, each `width` wide, the first ending at `start`.

The `+Inf` bucket is not counted, since histograms always add it.

- `start`: The upper bound of the first bucket.
- `width`: The width of each bucket.
- `count`: The number of buckets.

**Raises:** if `count` or `width` isn't positive.

### `exponential_buckets()`

```mojo
exponential_buckets(
    start: Float64,
    factor: Float64,
    count: Int,
) -> List[Float64]
```

Returns `count` buckets, the first ending at `start` and each one ending `factor` times higher than the last.

The `+Inf` bucket is not counted, since histograms always add it.

- `start`: The upper bound of the first bucket.
- `factor`: How many times higher each bound is than the one before.
- `count`: The number of buckets.

**Raises:** if `count` or `start` isn't positive, or `factor` isn't above 1.

### `default_buckets()`

```mojo
default_buckets() -> List[Float64]
```

Returns the default buckets that other Prometheus clients use: 5 ms to 10 s, suited to the latency of a network service.

### `Label`

A label name and its value.

Fields:

- `name`: The label's name.
- `value`: The label's value.

### `MetricsServer`

Serves a registry at `/metrics` from a background thread.

The server runs until `stop()` or the end of the process. Destroying the
`MetricsServer` doesn't stop it, since Mojo destroys a value right after
its last use, which would otherwise be the line that starts the server:

```mojo
_ = MetricsServer(port=9100)
run_app()
```

It answers in the text, OpenMetrics or protobuf format, whichever the
client's `Accept` header prefers.

Call `stop()` at the end of a program that you start with `mojo run`. Mojo
unloads the code there before the process exits, so a scrape at that very
moment would crash it. A program from `mojo build` doesn't need that.

A slow client doesn't hold up the others: each has its own thread, for up
to 64 at once, and 5 seconds to send its request. The metrics are collected
for one of them at a time. The server has no TLS or authentication, so bind it to an address that
only your Prometheus can reach.

#### `MetricsServer()`

```mojo
MetricsServer(
    *,
    port: UInt16,
    host: Ipv4Addr = .unspecified,
    registry: RegistryChoice = .default,
)
```

Binds the address and starts serving.

- `port`: The port, or 0 to pick a free one, which `port()` returns.
- `host`: The address to bind, which defaults to every IPv4 interface.
- `registry`: The registry to serve. `.none` serves no metrics.

**Raises:** if the address can't be bound or the thread can't start.

#### `port()`

```mojo
port() -> UInt16
```

Returns the port the server is bound to.

#### `wait()`

```mojo
wait()
```

Blocks until the process exits.

#### `stop()`

```mojo
stop()
```

Stops the server, and waits for requests in progress to end.

### `MetricsSender`

Sends a registry's metrics to an OpenTelemetry collector or to Prometheus, for services that Prometheus can't scrape.

```mojo
with MetricsSender("checkout"):
    serve()
```

A thread sends every metric each `interval`, as OTLP over HTTP, so your
code never waits for it. The first time is after a second. If the server
can't be reached, nothing is lost but detail: the next request has the
totals since the start.

It sends for as long as the `with` block runs, and once more at the end,
waiting for that for up to a second. Without `with`, Mojo destroys the
sender right after its last use, and that ends the sending too. Copies
share the thread.

#### `MetricsSender()`

```mojo
MetricsSender(
    service: String,
    *,
    endpoint: String = "",
    headers: Dict[String, String] = {},
    interval: Float64 = 15,
    registry: RegistryChoice = .default,
)
```

Starts to send metrics.

- `service`: The name of your service, which becomes its job in Prometheus. Use the same one as for its `Logger` and `Tracer`.
- `endpoint`: The address of the collector. If it's empty, that's the environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else `http://localhost:4318`. For Prometheus itself, it's like `http://localhost:9090/api/v1/otlp`.
- `headers`: Headers for each request, such as `Authorization`. If there are none, they come from the environment variable `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
- `interval`: The seconds between requests. Grafana expects 15 unless its data source says otherwise.
- `registry`: What to send.

**Raises:** if the endpoint, a header or the interval isn't valid, or the
thread can't start.

#### `flush()`

```mojo
flush() -> Bool
```

Sends the metrics now, and waits for the answer.

Call it before `exit()`, which ends the program without giving the
sender the time to send them once more.

**Returns:** whether they were sent.

### `Pusher`

Pushes a registry to a Pushgateway, for batch jobs that end before Prometheus could scrape them.

```mojo
var registry = Registry()
var done = Gauge("backup_last_success_time_seconds", "...", registry=registry)
done.set_to_current_time()
Pusher("http://localhost:9091", job="backup", registry=registry).push()
```

A service that keeps running should use `MetricsServer`.

#### `Pusher()`

```mojo
Pusher(url: String, *, job: String, registry: RegistryChoice = .default)
```

Creates a pusher. It doesn't connect until you push.

- `url`: The address of the Pushgateway, such as `http://localhost:9091` or `https://push.example.com`.
- `job`: The value of the `job` label.
- `registry`: What to push.

**Raises:** if the URL isn't valid or `job` is empty.

#### `group_by()`

```mojo
group_by(name: String, value: String)
```

Adds a label to the group that this pushes to, such as `instance`.

- `name`: The label's name.
- `value`: The label's value.

**Raises:** if the label name is invalid or already used.

#### `set_header()`

```mojo
set_header(name: String, value: String)
```

Sends a header with each request, such as `Authorization`.

Use `https` for secrets: with `http`, anyone on the way can read them.

- `name`: The header's name.
- `value`: The header's value.

**Raises:** if the name or value isn't valid, or the header is already set.

#### `basic_auth()`

```mojo
basic_auth(username: String, password: String)
```

Sends a user name and password with each request.

Use `https` for them: with `http`, anyone on the way can read them.

- `username`: The user name.
- `password`: The password.

**Raises:** if the header `Authorization` is already set.

#### `push()`

```mojo
push()
```

Replaces every metric in the group with the registry's.

**Raises:** if a metric already has one of the group's labels, or the push
fails.

#### `add()`

```mojo
add()
```

Replaces the metrics in the group that have the same name as one of the registry's, and keeps the others.

**Raises:** if a metric already has one of the group's labels, or the push
fails.

#### `delete()`

```mojo
delete()
```

Deletes every metric in the group.

**Raises:** if the request fails.

### `Registry`

A set of collectors that are scraped together.

A `Registry` is a handle: copies refer to the same collectors, and all of
them are safe to use from any thread.

#### `Registry()`

```mojo
Registry()
```

Creates an empty registry.

#### `register()`

```mojo
register(collector: T)
```

Adds a collector.

- `collector`: The collector. The registry keeps its own copy, which for the built-in metrics is another handle to the same data.

**Raises:** if a name is invalid, or already registered.

#### `unregister()`

```mojo
unregister(name: StringSpan) -> Bool
```

Removes the collector that produces `name`.

- `name`: Any name the collector describes.

**Returns:** whether a collector was removed.

#### `gather()`

```mojo
gather() -> List[MetricFamily]
```

Collects every metric, sorted by name.

**Returns:** the metric families.

#### `expose()`

```mojo
expose() -> String
```

Collects every metric and encodes it in the text format.

**Returns:** the body of a `/metrics` response.

#### `encode()`

```mojo
encode(format: Format) -> List[UInt8]
```

Collects every metric and encodes it in any format.

To serve metrics from your own HTTP server, pass the request's
`Accept` header to `Format.negotiate()`.

- `format`: The format.

**Returns:** the body of a `/metrics` response.

### `default_registry()`

```mojo
default_registry() -> Registry
```

Returns the process-wide registry that metrics join by default.

It starts with a `ProcessCollector`. To leave that out, call
`default_registry().unregister("process_cpu_seconds_total")`.

### `Format`

An exposition format.

- `.text`: The Prometheus text format 0.0.4, which everything can read.
- `.openmetrics`: OpenMetrics 1.0, which adds exemplars.
- `.protobuf`: The Prometheus protobuf format, which adds exemplars and native histograms.

#### `content_type()`

```mojo
content_type() -> StaticString
```

Returns the value of the `Content-Type` header.

#### `encode()`

```mojo
encode(families: List[MetricFamily]) -> List[UInt8]
```

Encodes metric families in this format.

- `families`: The families, such as from `Registry.gather()`.

**Returns:** the body of a `/metrics` response.

#### `negotiate()`

```mojo
negotiate(accept: StringSpan) -> Self
```

Returns the format that an `Accept` header prefers, or the text format if it names none of them.

- `accept`: The header's value.

### `Collector`

Something that produces metrics when scraped.

`Counter`, `Gauge`, `Histogram`, `Summary` and their `Vec` forms all
conform. Implement it yourself to export numbers that another system
already tracks.

A registry calls `collect()` from whichever thread handles the scrape, so
it must be safe to call while other threads use the collector.

#### `describe()`

```mojo
describe() -> List[String]
```

Returns every sample name this collector can produce, which the registry uses to reject duplicates.

#### `collect()`

```mojo
collect() -> List[MetricFamily]
```

Returns the current metrics.

### `MetricFamily`

All the metrics with one name.

Custom collectors build these:

```mojo
var family = MetricFamily("queue_depth", "Jobs waiting.", .gauge)
family.add(12, [Label("queue", "email")])
```

Fields:

- `name`: The metric name.
- `help`: What the metric measures.
- `type`: The type of every metric in the family.
- `metrics`: The metrics, which differ in their labels.
- `label_names`: The labels that every metric has, known even before there are any.
- `is_native`: Whether this is a native histogram.

#### `MetricFamily()`

```mojo
MetricFamily(name: String, help: String, type: MetricType)
```

Creates a family without metrics.

- `name`: The metric name.
- `help`: What the metric measures.
- `type`: The type of every metric in the family.

#### `add()`

```mojo
add(value: Float64)
```

Adds a value without labels.

- `value`: The value.

```mojo
add(value: Float64, var labels: List[Label])
```

Adds a value with labels.

- `value`: The value.
- `labels`: The labels.

### `MetricError`

A metric was created or used in a way that isn't valid.

Fields:

- `kind`: What was wrong.
- `detail`: The name or value at fault, or a description of the problem.

### `MetricErrorKind`

What was wrong with a metric.

- `.invalid_name`: A metric name doesn't match `[a-zA-Z_:][a-zA-Z0-9_:]*`.
- `.already_registered`: Another collector in the registry already uses the name.
- `.decreased_counter`: A counter was given a negative or NaN amount.
- `.invalid_buckets`: A histogram's bucket settings can't be used.
- `.wrong_label_count`: The number of label values isn't the number of label names.
- `.invalid_exemplar`: An exemplar's labels are invalid, repeated or too long.

### `PushError`

A push to a Pushgateway failed.

Fields:

- `kind`: Why it failed.
- `detail`: The value at fault, or a description of the problem.
- `status`: The HTTP status of a rejected push, or 0.

### `PushErrorKind`

Why a push to a Pushgateway failed.

- `.invalid_url`: The address isn't an `http` or `https` URL.
- `.invalid_header`: A header can't be sent.
- `.invalid_grouping`: A grouping label is invalid, repeated or already on a metric.
- `.connection`: The Pushgateway can't be reached, or the connection broke.
- `.rejected`: The Pushgateway answered with an error status.

### `OtlpError`

A `MetricsSender`, or a `Logger` that sends, can't be created.

Fields:

- `kind`: Why it can't be created.
- `detail`: The value at fault, or a description of the problem.

### `OtlpErrorKind`

Why metrics or logs can't be sent.

- `.invalid_url`: The address isn't an `http` or `https` URL.
- `.invalid_header`: A header can't be sent.
- `.invalid_interval`: The time between sending metrics isn't above 0.
- `.no_thread`: The system can't start the thread that sends.

---

Generated from the code by [generate.py](generate.py). To change this page, change the docstrings and run it again.
