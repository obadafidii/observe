"""Writes a Grafana dashboard and Prometheus alerts for a program's metrics.

    pixi run mojo run -I . examples/dashboards.mojo

Import checkout.json in Grafana, and add checkout.rules.yml to `rule_files` in
Prometheus.
"""

from observe import AlertRules, CounterVec, Dashboard, HistogramVec


def main() raises:
    # Both know the metrics that exist, with their types, labels and units.
    _ = CounterVec["method", "status"]("http_requests_total", "Requests.")
    _ = HistogramVec["method"](
        "http_request_duration_seconds", "How long requests take."
    )

    # `job` is the name of your service in Prometheus.
    var dashboard = Dashboard("Checkout", job="checkout")
    dashboard.save("checkout.json", overwrite=True)

    var alerts = AlertRules(job="checkout")
    alerts.slow("http_request_duration_seconds", above=0.5)
    alerts.save("checkout.rules.yml", overwrite=True)
    print("wrote checkout.json and checkout.rules.yml")
