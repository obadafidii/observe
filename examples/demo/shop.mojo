"""A pretend shop that sends its metrics, logs and traces, and writes its own
dashboard, shop.json.

    pixi run demo

That starts a Grafana for it too, with [run.sh](run.sh).
"""

from std.time import perf_counter, sleep

from observe import Dashboard, HistogramVec, Logger, MetricsSender, Tracer


def main() raises:
    var latency = HistogramVec["route"](
        "http_request_duration_seconds", "How long requests take."
    )
    var log = Logger.otlp("shop")
    var tracer = Tracer("shop")
    Dashboard("Shop", job="shop", logs=True).save("shop.json", overwrite=True)

    # It sends often, to fill the dashboard soon. The default is 15 seconds.
    with MetricsSender("shop", interval=5):
        var number = 0
        while True:
            number += 1
            with tracer.span("GET /orders") as span:
                var trace = span.context()
                var start = perf_counter()
                sleep(0.01 * Float64(number % 20))  # The work.
                latency.labels("/orders").observe(
                    perf_counter() - start, exemplar=trace.exemplar()
                )
                log.with_trace(trace).info("served", number=number)
