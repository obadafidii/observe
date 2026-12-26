<p align="center">
  <img src="docs/logo.svg" alt="A telescope made of fire" width="240">
</p>

<h1 align="center">observe</h1>

<p align="center">
  <a href="https://github.com/obadafidii/observe/actions/workflows/test.yml"><img src="https://github.com/obadafidii/observe/actions/workflows/test.yml/badge.svg?branch=main" alt="Tests"></a>
  <a href="docs"><img src="https://img.shields.io/badge/docs-4%20guides-2F81F7.svg" alt="Docs: 4 guides"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-F2A31B.svg" alt="License: Apache 2.0"></a>
  <a href="pixi.toml"><img src="https://img.shields.io/badge/mojo-1.3-F0562B.svg" alt="Mojo 1.3"></a>
</p>

Observability for Mojo services in one package: Prometheus metrics, structured logs, traces, and the Grafana dashboards and alerts to go with them. It's all Mojo, and only `https` needs a library, OpenSSL.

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

Label names are compile-time parameters, so an invalid name, a reserved one (`le`, `quantile`) or the wrong number of values doesn't compile:

```mojo
requests.labels("GET").inc()  # error: wrong number of label values
```

## Install

With [Pixi](https://pixi.sh), in your project's folder:

```sh
pixi workspace channel prepend https://conda.modular.com/max https://forge.mojolang.org
pixi add observe
```

Without a project yet, run `pixi init my-service && cd my-service` first. It needs Mojo 1.3, on Linux or macOS, or on Windows through WSL.

## What's in it

| | |
| --- | --- |
| [Metrics](docs/metrics.md) | Counters, gauges, histograms and summaries, for Prometheus to scrape, or sent as OTLP or to a Pushgateway |
| [Dashboards and alerts](docs/dashboards.md) | A Grafana dashboard and Prometheus alerts, generated from your metrics |
| [Logs](docs/logs.md) | Lines of JSON, ready for Loki, or sent as OTLP |
| [Traces](docs/traces.md) | Where the time went in each request, sent to Tempo or any OpenTelemetry collector |

They're connected: click a slow request on a dashboard to see its trace, and from there its logs.

```mojo
from observe import AlertRules, Dashboard, Logger, Tracer

var log = Logger("checkout")
var tracer = Tracer("checkout")

with tracer.span("POST /orders", traceparent=request_header) as request:
    with request.child("SELECT stock", kind=.client):
        query_stock()
    log.with_trace(request.context()).info("order placed", order_id=42)

Dashboard("Checkout", job="checkout", logs=True).save("checkout.json")
AlertRules(job="checkout").save("checkout.rules.yml")
```

## MAX (Experimental)

There's a dashboard and alerts for `max serve` too, and you don't need to write any Mojo. With MAX running and Docker started:

```sh
git clone https://github.com/obadafidii/observe && cd observe
docker compose -f max/docker-compose.yml up
```

Open http://localhost:3000/d/observe-max. The [max](max) folder says what it shows, and how to use it with your own Grafana.

## OpenTelemetry

Metrics, logs and traces can all go to one OpenTelemetry collector, or to any service that takes OTLP over HTTP:

```mojo
from observe import Logger, MetricsSender, Tracer

var log = Logger.otlp("checkout")
var tracer = Tracer("checkout")
with MetricsSender("checkout"):
    serve(log, tracer)
```

They read the standard `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS` and `OTEL_RESOURCE_ATTRIBUTES`, or take `endpoint=` and `headers=`. The same dashboards and alerts work with metrics that are sent and those that are scraped.

## Try it

With [Pixi](https://pixi.sh) installed and Docker running:

```sh
git clone https://github.com/obadafidii/observe && cd observe
pixi run demo
```

That runs [a small program](examples/demo/shop.mojo) and opens its dashboard in your browser. The first time, it downloads Grafana, which is about 1 GB.

There's a bigger demo too, with separate servers for metrics, logs and traces:

```sh
pixi run mojo run -I . examples/http_server.mojo  # leave this running
docker compose -f examples/grafana/docker-compose.yml up
```

Open http://localhost:3000/d/observe-demo-shop. Each dot on "HTTP request duration, p95 by method" is a request: click it, then "Trace of this request" to see where its time went, or "Logs of this request". To write the dashboard and alerts again after changing the metrics, add `generate` to the first command.

For a real web server, [examples/flare](examples/flare/server.mojo) connects observe to [flare](https://github.com/ehsanmok/flare), with metrics, logs and a trace for each request. There is also [a small example](examples) for each feature.

## Errors

Metrics raise a `MetricError`, pushes a `PushError`, alerts an `AlertError`, a tracer a `TraceError`, a `MetricsSender` or `Logger.otlp()` an `OtlpError`, and saving or checking a file a `FileError`. All have a `kind` to match on:

```mojo
try:
    pusher.push()
except error:
    match error.kind:
        case .connection:
            retry_later()
        case _:
            print(error)
```

## Limits

- `MetricsServer` has no TLS or authentication, and binds every IPv4 interface unless you pass `host=.localhost`. Keep its port away from the public, or put it behind a proxy.
- What sends uses `https` through OpenSSL 3. They can't send a client certificate.
- The default registry, sockets and mutex use standard library APIs that Mojo still marks private or experimental (`_Global`, `std.experimental`), so a new Mojo release can break them. So does `MetricsServer`'s socket timeout.
- Alerts are Prometheus rules. Grafana shows them, but Grafana-managed alerts aren't generated.
- OTLP goes over HTTP as JSON. There is no gRPC, protobuf or compression.
- If the collector hangs while your program ends, `mojo run` can crash after `main` returned, because it unloads the code of the thread that still waits. Programs from `mojo build` don't.
- A `Logger` doesn't rotate its file. With `logrotate`, use `copytruncate`.
- There is no OpenMetrics 2.0, gzip, summary quantiles, or native histogram resets.

## Development

Needs Mojo 1.3.

```sh
pixi run test
pixi run test-servers  # against Prometheus, Loki, Tempo, Grafana and more, in Docker
pixi run test-flare
pixi run bench
pixi run python docs/generate.py  # after changing the docs in the code
```

The tests run on Linux, macOS and Windows. Mojo runs on Windows through WSL, and so does this.


## AI Policy
This code was AI-Generated but *Human* reviewed. I want anything that has to do with observability in Modular's world (Mojo services or Max services) to find it easy to use `observe` so I have a longer term commitment to this project.

If you're contributing by raising a PR please kindly read the code your submitting and ensure it works. Please also watch the roadmap, I am not implementing all "fancy" features an observability library should have, so if you're AI comes up with a new "thing" that does not align with the goal and use of `observe` it _might_ be rejected. This [tweet](https://x.com/cuongleqq/status/2136665358589362450?Ki=h96UfzOqqTGsXI_ZV4Y&s=20) informs my belief on how observe should be built.

This project uses [Modular's skills](https://github.com/modular/skills) you can install it in your coding environment.

## Roadmap
[] Implement OTLP protobuf, gRPC and compression

[] Fix crash issue when `mojo run` is used.

[] Implement grafana based alert rules.

## License

[Apache 2.0](LICENSE). You can use, change and sell it, as long as you keep the license and [notices](NOTICE).
