"""Prometheus metrics: count and time what your service does.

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
"""

from .buckets import default_buckets, exponential_buckets, linear_buckets
from .counter import Counter, ExceptionCounter
from .errors import MetricError, MetricErrorKind, PushError, PushErrorKind
from .family import (
    Bucket,
    Exemplar,
    Label,
    Metric,
    MetricFamily,
    MetricType,
    NativeBucket,
    NativeBuckets,
)
from .format import Format
from .gauge import Gauge, GaugeFunc, InProgress
from .histogram import Histogram
from .instrument import Instrument
from .native_histogram import NativeHistogram
from .openmetrics import encode_openmetrics
from .process import ProcessCollector
from .protobuf import encode_protobuf
from .push import Pusher
from .registry import Collector, Registry, RegistryChoice, default_registry
from .sender import MetricsSender
from .server import MetricsServer
from .summary import Summary
from .text import encode_text
from .timer import Observer, Timer
from .vec import (
    CounterVec,
    GaugeVec,
    HistogramVec,
    MetricVec,
    NativeHistogramVec,
    SummaryVec,
)
