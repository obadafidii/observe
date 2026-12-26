from std.testing import (
    TestSuite,
    assert_almost_equal,
    assert_equal,
    assert_raises,
    assert_true,
)

from observe import (
    Counter,
    Format,
    Histogram,
    HistogramVec,
    Label,
    MetricError,
    MetricFamily,
    NativeBuckets,
    NativeHistogram,
    NativeHistogramVec,
    Registry,
    encode_openmetrics,
    encode_protobuf,
)


def _openmetrics(registry: Registry) raises -> String:
    return encode_openmetrics(registry.gather())


def test_openmetrics() raises:
    var r = Registry()
    Counter("a_total", 'With "quotes".', registry=r).inc()
    Counter("b", "No suffix.", registry=r).inc(2)
    var h = Histogram("h", "Help.", buckets=[0.5, 1], registry=r)
    h.observe(0.7)
    assert_equal(
        _openmetrics(r),
        (
            '# HELP a With \\"quotes\\".\n# TYPE a counter\na_total 1\n'
            "# HELP b No suffix.\n# TYPE b counter\nb_total 2\n"
            "# HELP h Help.\n# TYPE h histogram\n"
            'h_bucket{le="0.5"} 0\n'
            'h_bucket{le="1.0"} 1\n'
            'h_bucket{le="+Inf"} 1\n'
            "h_count 1\nh_sum 0.7\n# EOF\n"
        ),
    )


def test_exemplars() raises:
    var r = Registry()
    var c = Counter("c_total", "Help.", registry=r)
    c.inc(2, exemplar=[Label("trace_id", 'a"b')])
    assert_equal(c.value(), 2)
    var h = HistogramVec["l"]("h", "Help.", buckets=[1], registry=r)
    h.labels("x").observe(0.5, exemplar=[Label("trace_id", "low")])
    h.labels("x").observe(0.7, exemplar=[Label("trace_id", "latest")])
    h.labels("x").observe(5)
    var text = _openmetrics(r)
    assert_true('c_total 2 # {trace_id="a\\"b"} 2 1' in text, text)
    assert_true('le="1.0"} 2 # {trace_id="latest"} 0.7 1' in text, text)
    assert_true('le="+Inf"} 3\n' in text, text)
    # The older text format has no exemplars.
    assert_true("trace_id" not in r.expose())


def _is_exemplar_error(error: MetricError) -> Bool:
    return error.kind == .invalid_exemplar


def test_exemplar_limits() raises:
    var c = Counter("c_total", "Help.", registry=.none)
    c.inc(1, exemplar=[Label("k", "é" * 127)])
    with assert_raises(check=_is_exemplar_error):
        c.inc(1, exemplar=[Label("k", "é" * 128)])
    with assert_raises(check=_is_exemplar_error):
        c.inc(1, exemplar=[Label("bad-name", "x")])
    with assert_raises(check=_is_exemplar_error):
        c.inc(1, exemplar=[Label("a", "x"), Label("a", "y")])
    with assert_raises(error=MetricError(.decreased_counter, "-1.0")):
        c.inc(-1, exemplar=[Label("a", "x")])
    # A rejected exemplar doesn't count.
    assert_equal(c.value(), 1)


def _name(accept: String) -> String:
    var format = Format.negotiate(accept)
    match format:
        case .text:
            return "text"
        case .openmetrics:
            return "openmetrics"
        case .protobuf:
            return "protobuf"


def test_negotiation() raises:
    comptime proto_type = (
        "application/vnd.google.protobuf;"
        "proto=io.prometheus.client.MetricFamily;encoding=delimited"
    )
    assert_equal(_name(""), "text")
    assert_equal(_name("*/*"), "text")
    assert_equal(_name("text/html, image/png"), "text")
    assert_equal(_name("application/openmetrics-text"), "openmetrics")
    assert_equal(_name("application/openmetrics-text; version=9.0.0"), "text")
    assert_equal(_name(proto_type), "protobuf")
    assert_equal(_name(proto_type + ";q=0"), "text")
    assert_equal(_name("application/vnd.google.protobuf"), "text")
    # What Prometheus 3 sends, without and with native histograms.
    comptime text_types = (
        "application/openmetrics-text;version=1.0.0;escaping=allow-utf-8;q=0.5,"
        "application/openmetrics-text;version=0.0.1;q=0.4,"
        "text/plain;version=0.0.4;q=0.3,*/*;q=0.2"
    )
    assert_equal(_name(text_types), "openmetrics")
    assert_equal(_name(String(proto_type, ";q=0.6,", text_types)), "protobuf")
    assert_equal(
        _name(String(text_types, ",", proto_type, ";q=0.6")), "protobuf"
    )


def test_protobuf_bytes() raises:
    var family = MetricFamily("g", "H", .gauge)
    family.add(1, [Label("a", "b")])
    var expected: List[Byte] = [
        29,  # The message's length.
        10, 1, 103,  # name: "g"
        18, 1, 72,  # help: "H"
        24, 1,  # type: GAUGE
        34, 19,  # metric
        10, 6, 10, 1, 97, 18, 1, 98,  # label: a="b"
        18, 9, 9, 0, 0, 0, 0, 0, 0, 0xF0, 0x3F,  # gauge: 1.0
    ]  # fmt: skip
    assert_equal(encode_protobuf([family^]), expected)


def _native(h: NativeHistogram) -> NativeBuckets:
    return h.collect()[0].metrics[0].native.value().copy()


def test_native_histogram_indexes() raises:
    # A factor of 2 gives schema 0: bucket i ends at 2 ** i, inclusive.
    var h = NativeHistogram("h", "Help.", bucket_factor=2, registry=.none)
    for v in [0.0, 1e-300, 0.5, 0.75, 1.0, 1.5, 2.0, 2.1, -4.0]:
        h.observe(v)
    var n = _native(h)
    assert_equal(n.schema, 0)
    assert_equal(n.zero_count, 2)
    assert_equal(len(n.positive), 4)
    var indexes = [-1, 0, 1, 2]
    var counts: List[UInt64] = [1, 2, 2, 1]
    for i in range(4):
        assert_equal(n.positive[i].index, indexes[i])
        assert_equal(n.positive[i].count, counts[i])
    assert_equal(n.negative[0].index, 2)
    assert_equal(h.count(), 9)


def _is_bucket_error(error: MetricError) -> Bool:
    return error.kind == .invalid_buckets


def test_native_histogram_schemas() raises:
    for pair in [(1.0001, 8), (1.1, 3), (2.0, 0), (4.0, -1), (1e9, -4)]:
        var h = NativeHistogram(
            "h", "Help.", bucket_factor=pair[0], registry=.none
        )
        assert_equal(_native(h).schema, pair[1])
    with assert_raises(check=_is_bucket_error):
        _ = NativeHistogram("h", "Help.", bucket_factor=1, registry=.none)
    with assert_raises(check=_is_bucket_error):
        _ = NativeHistogram("h", "Help.", max_buckets=0, registry=.none)


def test_native_histogram_limits_buckets() raises:
    var h = NativeHistogram("h", "Help.", max_buckets=10, registry=.none)
    for i in range(1, 1001):
        h.observe(Float64(i))
    var n = _native(h)
    assert_true(len(n.positive) <= 10)
    assert_true(n.schema < 3)
    var total = UInt64(0)
    for bucket in n.positive:
        total += bucket.count
    assert_equal(total, 1000)


def test_native_histogram_special_values() raises:
    var h = NativeHistogram("h", "Help.", bucket_factor=2, registry=.none)
    var zero = Float64(0)
    h.observe(1 / zero)
    h.observe(-1 / zero)
    h.observe(zero / zero)
    var n = _native(h)
    assert_equal(n.positive[0].index, 1025)
    assert_equal(n.negative[0].index, 1025)
    # NaN is counted, but fits in no bucket.
    assert_equal(h.count(), 3)
    assert_equal(n.zero_count, 0)


def test_native_histogram_keeps_ten_exemplars() raises:
    var h = NativeHistogram("h", "Help.", registry=.none)
    for i in range(12):
        h.observe(Float64(i), exemplar=[Label("id", String(i))])
    var n = _native(h)
    assert_equal(len(n.exemplars), 10)
    assert_equal(n.exemplars[0].labels[0].value, "10")
    assert_equal(n.exemplars[1].labels[0].value, "11")
    assert_equal(n.exemplars[2].labels[0].value, "2")


def test_native_histogram_in_text() raises:
    var r = Registry()
    var h = NativeHistogramVec["l"]("h", "Help.", bucket_factor=1.5, registry=r)
    h.labels("x").observe(2)
    assert_equal(
        r.expose(),
        (
            "# HELP h Help.\n# TYPE h histogram\n"
            'h_bucket{l="x",le="+Inf"} 1\nh_sum{l="x"} 2\nh_count{l="x"} 1\n'
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
