# Examples

Run them from the repository's folder, such as with
`pixi run mojo run -I . examples/metrics.mojo`.

Start with `pixi run demo`. It runs [demo/shop.mojo](demo/shop.mojo), which sends
metrics, logs and traces, and opens its dashboard in your browser. It needs
Docker.

| | |
| --- | --- |
| [metrics.mojo](metrics.mojo) | Counters, gauges and histograms, served to Prometheus |
| [batch_job.mojo](batch_job.mojo) | Metrics of a job that ends, sent to a Pushgateway |
| [dashboards.mojo](dashboards.mojo) | A Grafana dashboard and alerts, written from the metrics |
| [logs.mojo](logs.mojo) | Lines of JSON with a trace ID |
| [traces.mojo](traces.mojo) | Where the time went in a request |
| [otlp.mojo](otlp.mojo) | Metrics, logs and traces, all sent to one OpenTelemetry collector |

Two show it all together:

- [http_server.mojo](http_server.mojo) is a pretend web service for the servers in [grafana](grafana), which run in Docker. The main [README](../README.md#try-it) shows how to start them.
- [flare](flare) is a real one, with the [flare](https://github.com/ehsanmok/flare) web framework. `pixi run flare-example` starts it. To observe your own flare service, copy [telemetry.mojo](flare/telemetry.mojo).
