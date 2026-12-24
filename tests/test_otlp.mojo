from std.math import inf, nan
from std.os import setenv, unsetenv
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)
from std.time import perf_counter_ns

from collector import Collector, after
from observe import (
    CounterVec,
    Gauge,
    Histogram,
    Label,
    Logger,
    MetricFamily,
    MetricsSender,
    NativeHistogram,
    Registry,
    Summary,
    TraceContext,
    Tracer,
)
from observe.metrics._otlp import metric_to_otlp

comptime trace_id = "4bf92f3577b34da6a3ce929d0e0e4736"
comptime span_id = "00f067aa0ba902b7"


def _encode(registry: Registry) -> String:
    """Returns the only family of a registry, as if it was 100 s after the
    epoch."""
    return metric_to_otlp(registry.gather()[0], 100)


def test_counter() raises:
    var r = Registry()
    var c = CounterVec["path"]("bytes_sent_bytes_total", 'A "b".', registry=r)
    c.labels('x"y').inc(2)
    c.labels("z").inc(1, exemplar=[Label("trace_id", "no ID")])
    var json = _encode(r)
    assert_true(
        json.startswith(
            '{"name":"bytes_sent_bytes_total","description":"A \\"b\\".",'
            '"unit":"By","sum":{"aggregationTemporality":2,'
            '"isMonotonic":true,"dataPoints":[{"timeUnixNano":"100000000000",'
            '"startTimeUnixNano":"1'
        ),
        json,
    )
    assert_true(
        '"attributes":[{"key":"path","value":{"stringValue":"x\\"y"}}],'
        '"asDouble":2.0}'
        in json,
        json,
    )
    # An invalid ID can't go where OTLP has the trace's.
    assert_true(
        '"filteredAttributes":[{"key":"trace_id","value":{"stringValue":"no'
        ' ID"}}]'
        in json,
        json,
    )


def test_gauge() raises:
    var r = Registry()
    var g = Gauge("x_seconds", "H", registry=r)
    g.set(-1.5)
    assert_equal(
        _encode(r),
        (
            '{"name":"x_seconds","description":"H","unit":"s","gauge":{'
            '"dataPoints":[{"timeUnixNano":"100000000000","asDouble":-1.5}]}}'
        ),
    )
    g.set(inf[.float64]())
    assert_true('"asDouble":"Infinity"' in _encode(r))
    g.set(-inf[.float64]())
    assert_true('"asDouble":"-Infinity"' in _encode(r))
    g.set(nan[.float64]())
    assert_true('"asDouble":"NaN"' in _encode(r))


def test_histogram() raises:
    var r = Registry()
    var h = Histogram("x", "H", buckets=[0.5, 1], registry=r)
    h.observe(0.5)
    h.observe(
        7,
        exemplar=[
            Label("trace_id", trace_id),
            Label("span_id", span_id),
            Label("user", "7"),
        ],
    )
    h.observe(8)
    var json = _encode(r)
    assert_true('"count":"3","sum":15.5,' in json, json)
    assert_true(
        '"explicitBounds":[0.5,1.0],"bucketCounts":["1","0","2"]' in json, json
    )
    assert_true(
        '"asDouble":7.0,"traceId":"'
        + trace_id
        + '","spanId":"'
        + span_id
        + '","filteredAttributes":[{"key":"user"'
        in json,
        json,
    )


def test_native_histogram() raises:
    var r = Registry()
    # Its buckets end at powers of 2.
    var h = NativeHistogram("x", "H", bucket_factor=2, registry=r)
    h.observe(0)
    h.observe(1)  # (0.5, 1]
    h.observe(1.5)  # (1, 2]
    h.observe(2)
    h.observe(10)  # (8, 16]
    h.observe(-3)  # [-4, -2)
    var json = _encode(r)
    assert_true('"exponentialHistogram":{"aggregationTemporality":2' in json)
    assert_true('"count":"6","sum":11.5,"scale":0,"zeroCount":"1"' in json)
    # OTLP's bucket i covers (2 ** i, 2 ** (i + 1)].
    assert_true(
        '"positive":{"offset":-1,"bucketCounts":["1","2","0","0","1"]}' in json,
        json,
    )
    assert_true('"negative":{"offset":1,"bucketCounts":["1"]}' in json, json)


def test_wide_native_histogram() raises:
    var r = Registry()
    var h = NativeHistogram("x", "H", bucket_factor=1.003, registry=r)
    h.observe(1e-38)
    h.observe(1)
    h.observe(1e300)
    var json = _encode(r)
    # 1123 powers of 2 fit in 320 buckets when each has 4.
    assert_true('"scale":-2,' in json, json)
    assert_equal(json.count('"1"'), 3)
    # 1e-38 is in (2 ** -128, 2 ** -124].
    assert_true('"offset":-32,"bucketCounts":["1",' in json, json)
    assert_true(json.count('"0"') < 320)


def test_empty_and_summary() raises:
    var r = Registry()
    var h = NativeHistogram("x", "H", registry=r)
    var json = _encode(r)
    assert_true('"count":"0","sum":0.0,' in json, json)
    assert_false("positive" in json)
    _ = h
    var other = Registry()
    var s = Summary("x", "H", registry=other)
    s.observe(2)
    json = _encode(other)
    assert_true('"summary":{"dataPoints":[{' in json, json)
    assert_true('"count":"1","sum":2.0}]}}' in json, json)


def test_sender() raises:
    var r = Registry()
    var g = Gauge("depth", "H", registry=r)
    _ = CounterVec["a"]("unused_total", "H", registry=r)
    var collector = Collector()
    var url = collector.url()
    with MetricsSender("shop", endpoint=url, interval=0.1, registry=r):
        g.set(1)
        var body = collector.answer()
        assert_true(body.startswith("POST /v1/metrics HTTP/1.1\r\n"), body)
        assert_true('"service.name","value":{"stringValue":"shop"}' in body)
        assert_true('"asDouble":1.0' in body, body)
        assert_false("unused" in body)
        g.set(2)
        while '"asDouble":2.0' not in collector.answer():
            pass


def test_sender_sends_at_the_end() raises:
    var r = Registry()
    var g = Gauge("depth", "H", registry=r)
    var collector = Collector()
    var start = perf_counter_ns()
    with MetricsSender("shop", endpoint=collector.url(), registry=r):
        g.set(3)
    # Nothing answers, so it gives up after a second.
    assert_true(perf_counter_ns() - start < 3_000_000_000)
    assert_true('"asDouble":3.0' in collector.answer())


def test_flush_fails() raises:
    var r = Registry()
    _ = Gauge("depth", "H", registry=r)
    var sender = MetricsSender("s", endpoint="http://127.0.0.1:1", registry=r)
    assert_false(sender.flush())


def test_logs() raises:
    var collector = Collector()
    var log = Logger.otlp("shop", endpoint=collector.url())
    var trace = TraceContext(traceparent=String(t"00-{trace_id}-{span_id}-01"))
    log.debug("not sent")
    var request = log.with_trace(trace).with_fields(user="ada", a=1)
    request.info('order "placed"', a=2, trace_id="mine")
    log.error("failed")
    var body = collector.answer()
    assert_true(log.flush())
    assert_true(body.startswith("POST /v1/logs HTTP/1.1\r\n"), body)
    assert_equal(body.count('"severityNumber"'), 2)
    assert_true(
        '"severityNumber":9,"severityText":"info","traceId":"'
        + trace_id
        + '","spanId":"'
        + trace.span_id()
        + '","body":{"stringValue":"order \\"placed\\""},"attributes":['
        '{"key":"user","value":{"stringValue":"ada"}},'
        '{"key":"a","value":{"intValue":"2"}},'
        '{"key":"fields.trace_id","value":{"stringValue":"mine"}}]}'
        in body,
        body,
    )
    assert_true(
        '"severityNumber":17,"severityText":"error",'
        '"body":{"stringValue":"failed"},"attributes":[]}'
        in body,
        body,
    )
    var time = Int(after(body, "timeUnixNano"))
    assert_true(time > 1_700_000_000_000_000_000)


def test_partly_rejected() raises:
    var collector = Collector()
    var log = Logger.otlp("shop", endpoint=collector.url())
    log.info("a")
    # It's reported on the standard error, but trying again wouldn't help.
    _ = collector.answer(
        "HTTP/1.1 200 OK\r\n\r\n"
        '{"partialSuccess":{"rejectedLogRecords":"1","errorMessage":"old"}}'
    )
    assert_true(log.flush())


def test_environment() raises:
    var collector = Collector()
    # The address of one signal is used as it is.
    _ = setenv("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", collector.url() + "/mine")
    _ = setenv("OTEL_EXPORTER_OTLP_HEADERS", "A=all")
    _ = setenv("OTEL_EXPORTER_OTLP_LOGS_HEADERS", "A=logs%20only")
    _ = setenv(
        "OTEL_RESOURCE_ATTRIBUTES",
        "service.name=ignored,region=eu%2C1,service.instance.id=pod-7,bad",
    )
    var log = Logger.otlp("shop")
    _ = unsetenv("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT")
    _ = unsetenv("OTEL_EXPORTER_OTLP_LOGS_HEADERS")
    _ = setenv("OTEL_EXPORTER_OTLP_ENDPOINT", collector.url())
    var tracer = Tracer("shop")
    _ = unsetenv("OTEL_EXPORTER_OTLP_ENDPOINT")
    _ = unsetenv("OTEL_EXPORTER_OTLP_HEADERS")
    _ = unsetenv("OTEL_RESOURCE_ATTRIBUTES")

    log.info("a")
    var body = collector.answer()
    assert_true(body.startswith("POST /mine HTTP/1.1\r\n"), body)
    assert_true("\r\nA: logs only\r\n" in body, body)
    assert_true('"region","value":{"stringValue":"eu,1"}' in body, body)
    assert_true('"service.instance.id","value":{"stringValue":"pod-7"' in body)
    assert_equal(body.count("service.instance.id"), 1)
    assert_false("ignored" in body)
    tracer.span("a").end()
    body = collector.answer()
    assert_true(body.startswith("POST /v1/traces HTTP/1.1\r\n"), body)
    assert_true("\r\nA: all\r\n" in body, body)
    # A thread that waits for an answer would outlive the test.
    assert_true(log.flush() and tracer.flush())


def test_every_signal_has_the_same_instance() raises:
    var collector = Collector()
    var url = collector.url()
    var log = Logger.otlp("shop", endpoint=url)
    var tracer = Tracer("shop", endpoint=url)
    log.info("a")
    var first = collector.answer()
    tracer.span("a").end()
    var second = collector.answer()
    assert_true(log.flush() and tracer.flush())
    comptime key = '"service.instance.id","value":'
    var id = after(String(first.split(key)[1]), "stringValue")
    assert_equal(id.byte_length(), 36)
    assert_equal(String(id[byte=14:15]), "4")
    assert_equal(id, after(String(second.split(key)[1]), "stringValue"))


def test_errors() raises:
    with assert_raises(contains="invalid URL for OTLP: ftp"):
        _ = Logger.otlp("shop", endpoint="ftp://a")
    with assert_raises(contains="cannot send OTLP"):
        _ = MetricsSender("shop", headers={"a b": "c"})
    with assert_raises(contains="interval must be above 0, got: 0.0"):
        _ = MetricsSender("shop", interval=0)
    with assert_raises(contains="interval must be above 0"):
        _ = MetricsSender("shop", interval=inf[.float64]())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
