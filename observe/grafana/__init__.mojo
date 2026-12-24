"""Grafana dashboards and Prometheus alerts, generated from your metrics.

## Dashboards

A `Dashboard` turns every metric you have into a Grafana dashboard. Create it
after your metrics:

```mojo
from observe import AlertRules, Dashboard

Dashboard("Checkout", job="checkout").save("checkout.json")
```

Commit the file, and import it in Grafana or provision it. Counters become
rates split by label, histograms become p50, p95 and p99, and a counter with a
label such as `status` gives you an error rate. Titles, units and descriptions
come from the metric's name and help text, so names like
`request_duration_seconds` work best. Add your own query with `add_panel()`.

## Alerts

`AlertRules` writes a Prometheus rule file. It starts with alerts that suit any
service: an instance down, the job missing, more than 5% errors, and file
descriptors running out. Add the ones that need your own threshold:

```mojo
var alerts = AlertRules(job="checkout")
alerts.slow("request_duration_seconds", above=0.5)  # p95 over 10 minutes
alerts.above("queue_depth", 100)
alerts.stale("backup_last_success_timestamp_seconds", after=86400)
alerts.save("checkout.rules.yml")
```

These fail if the metric doesn't exist or has the wrong type, so a rename can't
silently break an alert.

## Keep them up to date

Treat the files like code: commit them, and review what changes. `save()` never
replaces a file that has other content, unless you pass `overwrite=True`. An
edit to a generated file would be lost the next time, so change the code
instead, or import the dashboard once and own it from then on.

`check()` fails if a file isn't what `save()` would write now. Give your
service arguments for both:

```mojo
from std.sys import argv

if len(argv()) > 1:
    if argv()[1] == "check":
        dashboard.check("checkout.json")
        alerts.check("checkout.rules.yml")
    else:
        dashboard.save("checkout.json", overwrite=True)
        alerts.save("checkout.rules.yml", overwrite=True)
    return
```

Then run `check` in CI. A change to the metrics that leaves the files behind
fails with `checkout.json is out of date (from line 212): generate it again`.

## Logs on a dashboard

`Dashboard("Checkout", job="checkout", logs=True)` adds the [logs](logs.md) of
the service, with a search box. Name the logger after the Prometheus job, so
that it finds them. This needs Loki 3 or newer.

## MAX

`max_dashboard()` and `max_alerts()` are for MAX, Modular's server for AI
models: the time to the first token, tokens per second, errors, requests that
wait, the KV cache, and the GPUs. The folder [max](../max) has both ready to
use, without writing Mojo.

## Scraped or sent

The same dashboards and alerts work whether Prometheus scrapes your service or
a `MetricsSender` sends to it, and whether a collector reads the logs or a
`Logger.otlp()` sends them. Only the alert `InstanceDown` needs scraping. For a
service that sends, `JobMissing` tells you when the last instance is gone.
"""

from .alerts import AlertRules
from .dashboard import Dashboard
from .errors import AlertError, AlertErrorKind, FileError, FileErrorKind
from .max import max_alerts, max_dashboard
