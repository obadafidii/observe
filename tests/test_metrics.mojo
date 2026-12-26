from std.testing import (
    TestSuite,
    assert_almost_equal,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)
from std.time import sleep

from observe import (
    Counter,
    CounterVec,
    Gauge,
    GaugeFunc,
    Histogram,
    HistogramVec,
    MetricError,
    Registry,
    Summary,
    exponential_buckets,
    linear_buckets,
)


def test_counter() raises:
    var c = Counter("c_total", "Help.", registry=.none)
    assert_equal(c.value(), 0)
    c.inc()
    c.inc(2)
    c.inc(0.5)
    c.inc(0)
    assert_equal(c.value(), 3.5)
    c.inc(1e20)
    assert_equal(c.value(), 1e20 + 3.5)


def test_counter_rejects_decrease() raises:
    var c = Counter("c_total", "Help.", registry=.none)
    with assert_raises(error=MetricError(.decreased_counter, "-1.0")):
        c.inc(-1)
    with assert_raises(error=MetricError(.decreased_counter, "nan")):
        c.inc(Float64(0) / Float64(0))
    assert_equal(c.value(), 0)


def test_copies_share_value() raises:
    var a = Counter("c_total", "Help.", registry=.none)
    var b = a
    b.inc()
    assert_equal(a.value(), 1)


def test_count_exceptions() raises:
    var c = Counter("c_total", "Help.", registry=.none)
    with c.count_exceptions():
        pass
    assert_equal(c.value(), 0)
    var propagated = False
    try:
        with c.count_exceptions():
            raise Error("boom")
    except e:
        propagated = String(e) == "boom"
    assert_true(propagated)
    assert_equal(c.value(), 1)


def test_gauge() raises:
    var g = Gauge("g", "Help.", registry=.none)
    g.set(10)
    g.inc()
    g.inc(2.5)
    g.dec()
    g.dec(20)
    assert_equal(g.value(), -7.5)
    with g.track_in_progress():
        assert_equal(g.value(), -6.5)
    assert_equal(g.value(), -7.5)
    g.set_to_current_time()
    assert_true(g.value() > 1.7e9 and g.value() < 1e10)


def _seven() -> Float64:
    return 7


def test_gauge_func() raises:
    var r = Registry()
    _ = GaugeFunc[_seven]("seven", "Help.", registry=r)
    assert_equal(
        r.expose(), "# HELP seven Help.\n# TYPE seven gauge\nseven 7\n"
    )


def test_histogram_bounds_are_inclusive() raises:
    var r = Registry()
    var h = Histogram("h", "Help.", buckets=[1, 2.5, 5], registry=r)
    for v in [0.5, 1.0, 1.1, 2.5, 5.0, 5.1]:
        h.observe(v)
    assert_equal(h.count(), 6)
    assert_almost_equal(h.sum(), 15.2)
    var text = r.expose()
    assert_true('h_bucket{le="1"} 2\n' in text)
    assert_true('h_bucket{le="2.5"} 4\n' in text)
    assert_true('h_bucket{le="5"} 5\n' in text)
    assert_true('h_bucket{le="+Inf"} 6\n' in text)
    assert_true("h_count 6\n" in text)


def test_histogram_binary_search_matches_scan() raises:
    # 40 buckets take the binary search, and 32 the scan.
    var big = Histogram(
        "big", "Help.", buckets=linear_buckets(0, 1, 40), registry=.none
    )
    var small = Histogram(
        "small", "Help.", buckets=linear_buckets(0, 1, 32), registry=.none
    )
    for i in range(-2, 66):
        var v = Float64(i) / 2
        var expected = max(0, (i + 1) // 2)
        assert_equal(big._cell[].bucket_for(v), min(expected, 40))
        assert_equal(small._cell[].bucket_for(v), min(expected, 32))
    var nan = Float64(0) / Float64(0)
    assert_equal(big._cell[].bucket_for(nan), 40)
    assert_equal(small._cell[].bucket_for(nan), 32)


def test_histogram_validates_buckets() raises:
    with assert_raises(
        error=MetricError(.invalid_buckets, "bounds must strictly increase")
    ):
        _ = Histogram("h", "Help.", buckets=[1, 1], registry=.none)
    with assert_raises(
        error=MetricError(.invalid_buckets, "bounds must strictly increase")
    ):
        _ = Histogram("h", "Help.", buckets=[2, 1], registry=.none)
    # A final +Inf is accepted and not repeated.
    var h = Histogram(
        "h", "Help.", buckets=[1, Float64(1) / Float64(0)], registry=.none
    )
    assert_equal(len(h.collect()[0].metrics[0].buckets), 2)


def _is_bucket_error(error: MetricError) -> Bool:
    return error.kind == .invalid_buckets


def test_bucket_helpers() raises:
    assert_equal(linear_buckets(1, 2, 3), [1.0, 3.0, 5.0])
    assert_equal(exponential_buckets(1, 10, 3), [1.0, 10.0, 100.0])
    with assert_raises(check=_is_bucket_error):
        _ = linear_buckets(1, 0, 3)
    with assert_raises(check=_is_bucket_error):
        _ = exponential_buckets(0, 2, 3)
    with assert_raises(check=_is_bucket_error):
        _ = exponential_buckets(1, 1, 3)


def test_summary() raises:
    var r = Registry()
    var s = Summary("s", "Help.", registry=r)
    s.observe(1.5)
    s.observe(2)
    assert_equal(
        r.expose(),
        "# HELP s Help.\n# TYPE s summary\ns_sum 3.5\ns_count 2\n",
    )


def test_timer() raises:
    var h = Histogram("h", "Help.", registry=.none)
    with h.time():
        sleep(0.02)
    assert_equal(h.count(), 1)
    assert_true(h.sum() >= 0.02 and h.sum() < 1)
    try:
        with h.time():
            raise Error("boom")
    except:
        pass
    assert_equal(h.count(), 2)
    var g = Gauge("g", "Help.", registry=.none)
    with g.time():
        sleep(0.01)
    assert_true(g.value() >= 0.01)


def test_vec() raises:
    var r = Registry()
    var v = CounterVec["method", "status"]("v_total", "Help.", registry=r)
    v.labels("GET", 200).inc()
    v.labels("GET", "200").inc()
    var post = v.labels("POST", 500)
    post.inc(3)
    assert_equal(v.labels_from(["POST", "500"]).value(), 3)
    assert_equal(
        r.expose(),
        (
            "# HELP v_total Help.\n# TYPE v_total counter\n"
            'v_total{method="GET",status="200"} 2\n'
            'v_total{method="POST",status="500"} 3\n'
        ),
    )
    with assert_raises(
        error=MetricError(.wrong_label_count, "expected 2, got 1")
    ):
        _ = v.labels_from(["GET"])
    assert_true(v.remove("GET", 200))
    assert_false(v.remove("GET", 200))
    v.clear()
    assert_false("method" in r.expose())
    # A removed child still works.
    post.inc()
    assert_equal(post.value(), 4)


def test_vec_values_do_not_collide() raises:
    var v = CounterVec["a", "b"]("v_total", "Help.", registry=.none)
    v.labels("ab", "c").inc()
    v.labels("a", "bc").inc(2)
    v.labels("", "abc").inc(3)
    v.labels("abc", "").inc(4)
    v.labels("a,1", "").inc(5)
    v.labels("a", ",1").inc(6)
    assert_equal(v.labels("ab", "c").value(), 1)
    assert_equal(v.labels("a", "bc").value(), 2)
    assert_equal(v.labels("", "abc").value(), 3)
    assert_equal(v.labels("abc", "").value(), 4)
    assert_equal(v.labels("a,1", "").value(), 5)
    assert_equal(v.labels("a", ",1").value(), 6)
    # Both ways of naming a child find the same one.
    assert_equal(v.labels_from(["a,1", ""]).value(), 5)
    v.labels_from(["new", "é"]).inc(7)
    assert_equal(v.labels("new", "é").value(), 7)


def test_vec_histogram_buckets() raises:
    var r = Registry()
    var v = HistogramVec["route"]("v", "Help.", buckets=[1], registry=r)
    v.labels("/").observe(0.5)
    assert_true('v_bucket{route="/",le="1"} 1\n' in r.expose())
    var d = HistogramVec["route"]("d", "Help.", registry=r)
    d.labels("/").observe(0.5)
    assert_true('d_bucket{route="/",le="0.005"} 0\n' in r.expose())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
