# Dashboards and alerts

Grafana dashboards and Prometheus alerts, generated from your metrics.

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

## Reference

### `Dashboard`

A Grafana dashboard for every metric in a registry.

The names, types, labels, help texts and units of the metrics decide its
panels:

- Counters become rates, split by their labels.
- Histograms become their 50th, 95th and 99th percentiles.
- Gauges are shown as they are, and a gauge that holds a time as its age.
- A counter with a label such as `status` also gives an error rate.
- Exemplars of histograms show as dots.

```mojo
var dashboard = Dashboard("Checkout", job="checkout")
dashboard.save("checkout.json")
```

Create it after the metrics, since it only includes those that exist. The
file works with Grafana's import page and with file provisioning.

#### `Dashboard()`

```mojo
Dashboard(
    title: String,
    *,
    job: String = "",
    logs: Bool = False,
    registry: RegistryChoice = .default,
)
```

Creates a dashboard for the metrics in a registry.

- `title`: The dashboard's title. Importing one with the same title replaces it.
- `job`: The Prometheus job to show at first, or empty for all.
- `logs`: Whether to add the service's logs from Loki, version 3 or newer. The `Logger` needs the same name as the job.
- `registry`: The registry to read.

#### `add_panel()`

```mojo
add_panel(
    title: String,
    expr: String,
    *,
    unit: String = "short",
    legend: String = "",
    description: String = "",
)
```

Adds a panel for your own query, in a section called Custom.

- `title`: The panel's title.
- `expr`: The PromQL. Use `$job` and `$instance` to follow the dashboard's menus, and `$__rate_interval` as the range of a rate.
- `unit`: The Grafana unit, such as `s`, `bytes` or `percentunit`.
- `legend`: A template for the names of the series, such as `{{method}}`.
- `description`: The text behind the panel's info icon.

#### `to_json()`

```mojo
to_json() -> String
```

Returns the dashboard as JSON.

#### `save()`

```mojo
save(path: String, *, overwrite: Bool = False)
```

Writes the dashboard to a file, to commit and review like code.

This does nothing if the file is already the same.

- `path`: The file.
- `overwrite`: Whether to replace a file with other content, which loses any edits to it.

**Raises:** if the file has other content and `overwrite` is false, or it
can't be written.

#### `check()`

```mojo
check(path: String)
```

Checks that a saved file is what `save()` would write now.

Run it in CI, to catch a change to the metrics that someone forgot to
generate the file for.

- `path`: The file.

**Raises:** if the file is missing, differs or can't be read.

### `AlertRules`

Prometheus alerting rules for the metrics in a registry.

Some conditions are bad for any service, so it starts with rules for them:

- An instance is down, or the whole job is missing.
- More than 5% of a counter with a label such as `status` are errors.
- The process is close to its file descriptor limit.

The rest need a threshold that only you know:

```mojo
var alerts = AlertRules(job="checkout")
alerts.slow("request_duration_seconds", above=0.5)
alerts.above("queue_depth", 100)
alerts.stale("backup_last_success_timestamp_seconds", after=86400)
alerts.save("checkout.rules.yml")
```

Each checks that the metric exists, so renaming it can't silently break
its alert. Load the file with `rule_files` in Prometheus. Grafana shows the
alerts through its Prometheus data source.

#### `AlertRules()`

```mojo
AlertRules(*, job: String, registry: RegistryChoice = .default)
```

Creates the rules that need no thresholds.

- `job`: The name of the service's job in Prometheus.
- `registry`: The registry to read.

#### `slow()`

```mojo
slow(
    histogram: String,
    *,
    above: Float64,
    quantile: Float64 = 0.94999999999999996,
    wait: String = "10m",
)
```

Warns when a quantile of a histogram is above a limit.

For a `NativeHistogram`, this never fires unless Prometheus has
`scrape_native_histograms: true`.

- `histogram`: The name of the histogram.
- `above`: The limit, in the histogram's unit.
- `quantile`: Which quantile, from 0 to 1.
- `wait`: How long it has to stay above, such as `10m`.

**Raises:** if there is no such histogram, or a number can't be used.

#### `above()`

```mojo
above(gauge: String, limit: Float64, *, wait: String = "10m")
```

Warns when a gauge is above a limit.

- `gauge`: The name of the gauge.
- `limit`: The limit.
- `wait`: How long it has to stay above, such as `10m`.

**Raises:** if there is no such gauge, or the limit can't be used.

#### `below()`

```mojo
below(gauge: String, limit: Float64, *, wait: String = "10m")
```

Warns when a gauge is below a limit.

- `gauge`: The name of the gauge.
- `limit`: The limit.
- `wait`: How long it has to stay below, such as `10m`.

**Raises:** if there is no such gauge, or the limit can't be used.

#### `stale()`

```mojo
stale(gauge: String, *, after: Float64)
```

Warns when the time in a gauge is too long ago, such as the last success of a backup.

- `gauge`: The name of a gauge that holds a Unix time.
- `after`: How many seconds ago is too long.

**Raises:** if there is no such gauge, its name doesn't end in
`_timestamp_seconds` or `_time_seconds`, or `after` can't be used.

#### `to_yaml()`

```mojo
to_yaml() -> String
```

Returns the rules as a Prometheus rule file.

#### `save()`

```mojo
save(path: String, *, overwrite: Bool = False)
```

Writes the rules to a file, to commit and review like code.

This does nothing if the file is already the same.

- `path`: The file.
- `overwrite`: Whether to replace a file with other content, which loses any edits to it.

**Raises:** if the file has other content and `overwrite` is false, or it
can't be written.

#### `check()`

```mojo
check(path: String)
```

Checks that a saved file is what `save()` would write now.

Run it in CI, to catch a change to the metrics that someone forgot to
generate the file for.

- `path`: The file.

**Raises:** if the file is missing, differs or can't be read.

### `max_dashboard()`

```mojo
max_dashboard(*, title: String = "MAX", job: String = "") -> Dashboard
```

Returns a dashboard for `max serve`, and for the GPUs it runs on.

It shows how fast answers start and continue, tokens per second, errors,
how many requests run and wait, batches, the KV cache, and the GPUs. MAX
serves these metrics on port 8001, and Prometheus has to scrape them. The
GPU panels need NVIDIA's DCGM exporter or AMD's Device Metrics Exporter.

```mojo
max_dashboard(job="max").save("max.json")
```

This is also ready to use, without Mojo, in the folder
[max](https://github.com/obadafidii/observe/tree/main/max).

- `title`: The dashboard's title.
- `job`: The Prometheus job to show at first, or empty for all.

### `max_alerts()`

```mojo
max_alerts(*, job: String, first_token: Float64 = 0) -> AlertRules
```

Returns alerts for `max serve`.

- An instance is down, or the whole job is missing.
- More than 5% of the requests fail with a 5xx status.
- Requests lose their place in the KV cache for lack of room, which wastes
  work. This one needs `max serve --legacy`.
- The first token takes too long, if you set a limit.

```mojo
max_alerts(job="max", first_token=2).save("max.rules.yml")
```

- `job`: The name of MAX's job in Prometheus.
- `first_token`: The most seconds that 95% of the answers may take to start, or 0 for no such alert.

### `AlertError`

An alert can't be created.

Fields:

- `kind`: Why it can't be created.
- `detail`: The metric or value at fault.

### `AlertErrorKind`

Why an alert can't be created.

- `.unknown_metric`: No metric in the registry has this name.
- `.wrong_type`: The metric's type doesn't suit this alert.
- `.invalid_threshold`: A threshold can't be used.

### `FileError`

A generated file can't be saved, or isn't current.

Fields:

- `kind`: What went wrong.
- `path`: The file.
- `detail`: Where the file differs, or the system's error message.

### `FileErrorKind`

Why a generated file can't be saved, or isn't current.

- `.would_overwrite`: The file has other content, which saving would replace.
- `.missing`: The file to check doesn't exist.
- `.out_of_date`: The file to check isn't what the code generates now.
- `.io`: The file can't be read or written.

---

Generated from the code by [generate.py](generate.py). To change this page, change the docstrings and run it again.
