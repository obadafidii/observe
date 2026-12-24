"""A pretend web service, with its own Grafana dashboard, alerts, logs
and traces.

Run it, then open http://localhost:9100/metrics. With the argument `generate`,
it writes the dashboard and alerts that `examples/grafana` uses, and with
`check` it fails if they're out of date.
"""

from std.random import random_float64, random_si64
from std.sys import argv
from std.time import perf_counter_ns, sleep

from mojoorb import (
    AlertRules,
    CounterVec,
    Dashboard,
    Gauge,
    HistogramVec,
    Logger,
    MetricsServer,
    NativeHistogramVec,
    Tracer,
)

comptime folder = "examples/grafana/"


def generate(*, only_check: Bool) raises:
    """Writes or checks the dashboard and alerts for the metrics that exist."""
    var dashboard = Dashboard("Demo shop", job="demo", logs=True)
    var alerts = AlertRules(job="demo")
    alerts.slow("shop_http_request_duration_seconds", above=0.5)
    alerts.above("shop_http_requests_in_flight", 100)

    if only_check:
        dashboard.check(folder + "dashboards/demo.json")
        alerts.check(folder + "demo.rules.yml")
    else:
        # Git keeps the old version, so replacing it loses nothing.
        dashboard.save(folder + "dashboards/demo.json", overwrite=True)
        alerts.save(folder + "demo.rules.yml", overwrite=True)


def main() raises:
    var requests = CounterVec["method", "status"](
        "http_requests_total", "Requests served.", namespace="shop"
    )
    var latency = HistogramVec["method"](
        "http_request_duration_seconds",
        "How long requests take.",
        namespace="shop",
        buckets=[0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.5],
    )
    # Prometheus stores this one with `scrape_native_histograms: true`.
    var database = NativeHistogramVec["query"](
        "db_query_duration_seconds",
        "How long database queries take.",
        namespace="shop",
    )
    var in_flight = Gauge(
        "http_requests_in_flight", "Requests running now.", namespace="shop"
    )

    if len(argv()) > 1:
        generate(only_check=argv()[1] == "check")
        return

    var server = MetricsServer(port=9100)
    print("http://localhost:", server.port(), "/metrics", sep="")

    # A real service would log to the standard output, for its platform to
    # collect. The demo's collector runs in Docker, and reads this file.
    var log = Logger("demo", path=folder + "logs/demo.log")
    log.info("server started", port=server.port())

    # To the port that Tempo has in the demo.
    var tracer = Tracer("demo")

    var methods: List[String] = ["GET", "POST", "DELETE"]
    var queries: List[String] = ["cart", "stock"]
    while True:
        var method = methods[Int(random_si64(0, 2))]
        var query = queries[Int(random_si64(0, 1))]
        var status = 500 if random_float64() < 0.02 else 200
        # A real service would pass the request's `traceparent` header too.
        var request = tracer.span(method + " /orders")
        var trace = request.context()
        var start = perf_counter_ns()
        with in_flight.track_in_progress():
            with request.child("SELECT " + query, kind=.client):
                with database.labels(query).time():
                    sleep(random_float64(0.0, 0.03))
            with request.child("render"):
                sleep(random_float64(0.0, 0.02))
        request.set("http.request.method", method)
        request.set("http.response.status_code", status)
        if status == 500:
            request.fail("out of stock")
        request.end()
        var seconds = Float64(perf_counter_ns() - start) / 1e9

        latency.labels(method).observe(seconds, exemplar=trace.exemplar())
        requests.labels(method, status).inc()

        var request_log = log.with_trace(trace).with_fields(method=method)
        if status == 500:
            request_log.error("request failed", error="out of stock")
        request_log.info("request served", status=status, seconds=seconds)
