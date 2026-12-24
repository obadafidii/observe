"""Metrics, logs and traces, all sent to one address as OTLP.

It needs a collector on port 4318. This one comes with Prometheus, Loki, Tempo
and Grafana, for local use only:

    docker run -p 127.0.0.1:3000:3000 -p 127.0.0.1:4318:4318 grafana/otel-lgtm
    pixi run mojo run -I . examples/otlp.mojo

Then open http://localhost:3000/explore. For a collector somewhere else, set
`OTEL_EXPORTER_OTLP_ENDPOINT`.
"""

from std.time import sleep

from observe import CounterVec, HistogramVec, Logger, MetricsSender, Tracer


def main() raises:
    var orders = CounterVec["status"]("orders_total", "Orders placed.")
    var latency = HistogramVec["step"](
        "order_duration_seconds", "How long each step of an order takes."
    )
    var log = Logger.otlp("checkout", stream=.stdout)
    var tracer = Tracer("checkout")

    # It sends every 15 seconds while the block runs, and once at the end.
    with MetricsSender("checkout"):
        for number in range(1, 6):
            with tracer.span("POST /orders") as request:
                var trace = request.context()
                with request.child("charge card", kind=.client):
                    sleep(0.02 * Float64(number))
                latency.labels("charge").observe(
                    0.02 * Float64(number), exemplar=trace.exemplar()
                )
                orders.labels("ok").inc()
                log.with_trace(trace).info("order placed", number=number)

    if not (log.flush() and tracer.flush()):
        print("nothing takes OTLP at port 4318")
