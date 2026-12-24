"""Metrics that Prometheus can read, at http://localhost:9100/metrics.

    pixi run mojo run -I . examples/metrics.mojo
"""

from std.time import sleep

from observe import CounterVec, Gauge, HistogramVec, MetricsServer


def main() raises:
    # A counter only goes up. The labels split it: one series for each result.
    var jobs = CounterVec["result"]("jobs_total", "Jobs that ended.")
    # A histogram counts durations or sizes, to find the slowest 5%.
    var duration = HistogramVec["kind"](
        "job_duration_seconds",
        "How long jobs take.",
        buckets=[0.01, 0.05, 0.1, 0.5],
    )
    # A gauge goes up and down.
    var waiting = Gauge("jobs_waiting", "Jobs in the queue.")

    # It answers from a thread of its own, and stops with `stop()`.
    var server = MetricsServer(port=9100)
    print("http://localhost:", server.port(), "/metrics", sep="")

    for i in range(100_000):
        waiting.set(Float64(i % 7))
        with duration.labels("resize" if i % 2 == 0 else "upload").time():
            sleep(0.02)
        jobs.labels("failed" if i % 10 == 0 else "ok").inc()
    server^.stop()
