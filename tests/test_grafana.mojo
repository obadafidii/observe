from std.os import remove
from std.os.path import exists
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from observe import (
    AlertError,
    AlertRules,
    Counter,
    CounterVec,
    Dashboard,
    FileError,
    Gauge,
    GaugeVec,
    Histogram,
    HistogramVec,
    NativeHistogram,
    ProcessCollector,
    Registry,
    Summary,
    max_alerts,
    max_dashboard,
)
from observe._json import JsonWriter, json_string
from observe.grafana._words import (
    base_name,
    pascal_case,
    rate_unit,
    shared_prefix,
    title,
    unit,
)

comptime scope = '{job=~\\"$job\\",instance=~\\"$instance\\"'
"""The start of every selector, as it looks inside JSON."""


def _json(registry: Registry) -> String:
    return Dashboard("Test", registry=registry).to_json()


def _assert_expr(json: String, expr: String) raises:
    assert_true(String(t'"expr": "{expr}"') in json, json)


def test_json() raises:
    assert_equal(json_string('a"b\\c\nd\te é'), '"a\\"b\\\\c\\nd\\u0009e é"')
    var json = JsonWriter()
    json.begin_object()
    json.begin_array("empty")
    json.end_array()
    json.begin_array("list")
    json.raw("", 1)
    json.string("", "x")
    json.end_array()
    json.bool("yes", True)
    json.end_object()
    assert_equal(
        json^.into_string(),
        (
            '{\n  "empty": [],\n  "list": [\n    1,\n    "x"\n  ],\n  "yes":'
            " true\n}"
        ),
    )


def test_words() raises:
    assert_equal(title("http_requests_total"), "HTTP requests")
    assert_equal(title("shop_http_requests_total", "shop_"), "HTTP requests")
    assert_equal(title("db_query_duration_seconds"), "DB query duration")
    assert_equal(title("gc_pause_seconds_total"), "Gc pause")
    assert_equal(title("total"), "Total")
    assert_equal(
        base_name("backup_success_timestamp_seconds"), "backup_success"
    )
    assert_equal(pascal_case("http_requests_total"), "HTTPRequests")
    assert_equal(unit("a_bytes"), "bytes")
    assert_equal(unit("a"), "short")
    assert_equal(rate_unit("a_bytes_total"), "Bps")
    assert_equal(rate_unit("a_requests_total"), "reqps")
    assert_equal(rate_unit("a_seconds_total"), "percentunit")
    assert_equal(shared_prefix(["shop_a", "shop_b_total"]), "shop_")
    assert_equal(shared_prefix(["shop_a", "db_b"]), "")
    assert_equal(shared_prefix(["shop_a"]), "")
    # There would be no title left for the second one.
    assert_equal(shared_prefix(["shop_a", "shop_total"]), "")


def test_counters() raises:
    var r = Registry()
    _ = CounterVec["a", "b", "c"]("x_total", "Help.", registry=r)
    _ = Counter("plain", "Help.", registry=r)
    var json = _json(r)
    # Only two labels, even though there are no children yet.
    _assert_expr(
        json,
        "sum by (a, b) (rate(x_total" + scope + "}[$__rate_interval]))",
    )
    assert_true('"legendFormat": "{{a}} {{b}}"' in json)
    # Stored as plain or plain_total, which depends on the scrape format.
    assert_true('__name__=~\\"plain(_total)?\\"' in json)


def test_error_rate() raises:
    var r = Registry()
    _ = CounterVec["status"]("x_total", "Help.", registry=r)
    assert_true('"title": "Error rate"' in _json(r))
    assert_true("XFailing" in AlertRules(job="j", registry=r).to_yaml())
    _ = r.unregister("x_total")
    _ = CounterVec["method"]("x_total", "Help.", registry=r)
    assert_false('"title": "Error rate"' in _json(r))
    assert_false("XFailing" in AlertRules(job="j", registry=r).to_yaml())


def test_histograms() raises:
    var r = Registry()
    _ = Histogram("classic_seconds", "Help.", registry=r)
    _ = NativeHistogram("native_seconds", "Help.", registry=r)
    var json = _json(r)
    _assert_expr(
        json,
        (
            "histogram_quantile(0.99, sum by (le) (rate(classic_seconds_bucket"
            + scope
            + "}[$__rate_interval])))"
        ),
    )
    _assert_expr(
        json,
        (
            "histogram_quantile(0.99, sum(rate(native_seconds"
            + scope
            + "}[$__rate_interval])))"
        ),
    )


def test_other_types() raises:
    var r = Registry()
    _ = Summary("size_bytes", "Help.", registry=r)
    _ = GaugeVec["room"]("temperature_celsius", "Help.", registry=r)
    _ = Gauge("backup_timestamp_seconds", "Help.", registry=r)
    var json = _json(r)
    assert_true('"title": "Size, average"' in json)
    _assert_expr(json, "temperature_celsius" + scope + "}")
    assert_true('"legendFormat": "{{room}} {{instance}}"' in json)
    assert_true('"title": "Backup, time since"' in json)
    _assert_expr(json, "time() - backup_timestamp_seconds" + scope + "}")


def test_process_panels_do_not_depend_on_this_system() raises:
    # Reading one here can fail, but the service may run somewhere else.
    var r = Registry()
    r.register(ProcessCollector())
    var json = _json(r)
    _assert_expr(json, "process_resident_memory_bytes" + scope + "}")
    assert_true(
        'label_values({__name__=\\"process_cpu_seconds_total\\"}, job)' in json
    )
    assert_true(
        'label_values({__name__=~\\"up|target_info\\"}, job)'
        in _json(Registry())
    )


def test_dashboard_settings() raises:
    var dashboard = Dashboard(
        "Café: Checkout!", job="shop", registry=Registry()
    )
    dashboard.add_panel("Mine", 'x{job="$job"}', unit="s", legend="{{a}}")
    var json = dashboard.to_json()
    assert_true('"uid": "observe-caf-checkout"' in json)
    assert_true('"title": "Custom"' in json)
    assert_true('"expr": "x{job=\\"$job\\"}"' in json)
    var long = Dashboard("x" * 100, registry=Registry()).to_json()
    assert_true(String(t'"uid": "observe-{"x" * 30}"') in long, long)


def _alerts() raises -> AlertRules:
    var r = Registry()
    _ = Histogram("latency_seconds", "Help.", registry=r)
    _ = NativeHistogram("size_bytes", "Help.", registry=r)
    _ = Gauge("queue_depth", "Help.", registry=r)
    _ = Gauge("backup_timestamp_seconds", "Help.", registry=r)
    return AlertRules(job='a"b', registry=r)


def test_alerts() raises:
    var alerts = _alerts()
    alerts.slow("latency_seconds", above=0.5, quantile=0.99, wait="1m")
    alerts.slow("size_bytes", above=1000)
    alerts.above("queue_depth", 100)
    alerts.below("queue_depth", 1.5)
    alerts.stale("backup_timestamp_seconds", after=86400)
    var yaml = alerts.to_yaml()
    for expected in [
        (
            'expr: "absent(up{job=\\"a\\\\\\"b\\"}) and'
            ' absent(target_info{job=\\"a\\\\\\"b\\"})"'
        ),
        "alert: LatencySlow",
        "[5m]))) > 0.5",
        "for: 1m",
        "alert: SizeSlow",
        "alert: QueueDepthHigh",
        "alert: QueueDepthLow",
        '} > 100"',
        "} < 1.5",
        "alert: BackupStale",
        "} > 86400",
    ]:
        assert_true(expected in yaml, yaml)


def _is_wrong_type(error: AlertError) -> Bool:
    return error.kind == .wrong_type


def _is_threshold(error: AlertError) -> Bool:
    return error.kind == .invalid_threshold


def test_alert_errors() raises:
    var alerts = _alerts()
    with assert_raises(error=AlertError(.unknown_metric, "typo")):
        alerts.above("typo", 1)
    with assert_raises(check=_is_wrong_type):
        alerts.above("latency_seconds", 1)
    with assert_raises(check=_is_wrong_type):
        alerts.slow("queue_depth", above=1)
    with assert_raises(check=_is_wrong_type):
        alerts.stale("queue_depth", after=1)
    with assert_raises(check=_is_threshold):
        alerts.slow("latency_seconds", above=1, quantile=1)
    with assert_raises(check=_is_threshold):
        alerts.above("queue_depth", Float64(0) / Float64(0))


def _would_overwrite(error: FileError) -> Bool:
    return error.kind == .would_overwrite and error.detail == "from line 2"


def _is_missing(error: FileError) -> Bool:
    return error.kind == .missing


def _is_out_of_date(error: FileError) -> Bool:
    return error.kind == .out_of_date


def _is_io(error: FileError) -> Bool:
    return error.kind == .io


def test_saving_never_replaces_other_content() raises:
    comptime path = "/tmp/observe_test_dashboard.json"
    if exists(path):
        remove(path)
    var old = Dashboard("Old", registry=Registry())
    var new = Dashboard("New", registry=Registry())
    with assert_raises(check=_is_missing):
        old.check(path)
    old.save(path)
    old.save(path)  # The same content is fine.
    old.check(path)
    with assert_raises(check=_would_overwrite):
        new.save(path)
    old.check(path)
    with assert_raises(check=_is_out_of_date):
        new.check(path)
    new.save(path, overwrite=True)
    new.check(path)
    # The start of a file isn't the file.
    with open(path, "a") as file:
        file.write("x")
    with assert_raises(check=_is_out_of_date):
        new.check(path)
    remove(path)
    with assert_raises(check=_is_io):
        new.save("/tmp")  # A folder.


def test_saving_alerts() raises:
    comptime path = "/tmp/observe_test_rules.yml"
    if exists(path):
        remove(path)
    var alerts = _alerts()
    alerts.save(path)
    alerts.check(path)
    alerts.above("queue_depth", 100)
    with assert_raises(check=_is_out_of_date):
        alerts.check(path)
    alerts.save(path, overwrite=True)
    alerts.check(path)
    remove(path)


def test_logs() raises:
    var r = Registry()
    _ = Histogram("x_seconds", "Help.", registry=r)
    assert_false("loki" in _json(r))
    var json = Dashboard("Test", logs=True, registry=r).to_json()
    assert_true('"title": "Logs"' in json)
    assert_true('"type": "logs"' in json)
    _assert_expr(
        json,
        (
            "sum by (detected_level)"
            ' (count_over_time({service_name=~\\"$job\\"} |= `$search`'
            " [$__auto]))"
        ),
    )


def test_exemplars_are_only_for_histograms() raises:
    var r = Registry()
    _ = Counter("x_total", "Help.", registry=r)
    assert_false('"exemplar": true' in _json(r))
    _ = Histogram("x_seconds", "Help.", registry=r)
    assert_equal(_json(r).count('"exemplar": true'), 3)


def test_only_one_panel_has_exemplars() raises:
    # The dots would hide the percentiles.
    var r = Registry()
    _ = HistogramVec["a"]("x_seconds", "Help.", registry=r)
    assert_equal(_json(r).count('"exemplar": true'), 1)


def test_max() raises:
    var dashboard = max_dashboard(title="Models", job="chat")
    dashboard.add_panel("Mine", "my_metric")
    var json = dashboard.to_json()
    assert_true('"uid": "observe-models"' in json, json)
    assert_true('"chat"' in json)
    # Your own panels come before the details of the engine.
    var mine = json.find('"title": "Mine"').value()
    assert_true(json.find('"title": "GPUs"').value() < mine)
    assert_true(json.find('"title": "Batches and KV').value() > mine)
    # MAX's metrics have other names since 26.8.
    assert_true("rate(max_request_count_total{" in json)
    assert_true("rate(maxserve_request_count_total{" in json)

    var alerts = max_alerts(job="chat").to_yaml()
    assert_true("MaxRequestsFailing" in alerts and "JobMissing" in alerts)
    assert_false("MaxFirstTokenSlow" in alerts)
    alerts = max_alerts(job="chat", first_token=1.5).to_yaml()
    assert_true("> 1500.0" in alerts and "more than 1.5 s" in alerts, alerts)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
