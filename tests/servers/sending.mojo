"""A service that sends its metrics, logs and traces to the collector over
https, since nothing scrapes it or reads its logs.

    sending generate FOLDER    writes its dashboard and alerts
    sending                    runs until it's stopped
"""

from std.sys import argv
from std.time import sleep

from observe import (
    AlertRules,
    CounterVec,
    Dashboard,
    HistogramVec,
    Logger,
    MetricsSender,
    NativeHistogram,
    Summary,
    Tracer,
)

comptime job = "sending"
comptime url = "https://localhost:4319"


def main() raises:
    var requests = CounterVec["status"]("send_requests_total", "Requests.")
    var latency = HistogramVec["route"](
        "send_request_duration_seconds", "Latency."
    )
    var queries = NativeHistogram("send_query_duration_seconds", "Queries.")
    var sizes = Summary("send_response_bytes", "Sizes.")

    if len(argv()) > 1:
        var folder = String(argv()[2])
        Dashboard("Sending", job=job, logs=True).save(
            folder + "/sending.json", overwrite=True
        )
        AlertRules(job=job).save(folder + "/sending.rules.yml", overwrite=True)
        return

    var headers = {"Authorization": "Bearer test-token"}
    var log = Logger.otlp(job, endpoint=url, headers=headers)
    var tracer = Tracer(job, endpoint=url, headers=headers)
    with MetricsSender(job, endpoint=url, headers=headers, interval=2):
        while True:
            for i in range(20):
                var span = tracer.span("GET /")
                var trace = span.context()
                latency.labels("/").observe(
                    0.01 * Float64(i), exemplar=trace.exemplar()
                )
                queries.observe(0.001 * Float64(i), exemplar=trace.exemplar())
                sizes.observe(100)
                requests.labels(500 if i == 0 else 200).inc()
                var request_log = log.with_trace(trace)
                if i == 0:
                    request_log.warning("slow", number=i, route="/")
                else:
                    request_log.info("served", number=i, route="/")
                span.event("checked", number=i)
                span.link(traceparent=trace.traceparent(), reason="test")
                span.end()
                sleep(0.05)
