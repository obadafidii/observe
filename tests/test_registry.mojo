from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from observe import (
    Collector,
    Counter,
    Gauge,
    GaugeVec,
    Histogram,
    Label,
    MetricError,
    MetricFamily,
    Registry,
    default_registry,
)
from observe.metrics._names import is_valid_label_name, is_valid_metric_name
from observe.metrics.text import format_value


def test_names() raises:
    for good in ["a", "_a", "a:b", ":a", "A9_"]:
        assert_true(is_valid_metric_name(good), good)
    for bad in ["", "9a", "a-b", "a b", "é", "a.b"]:
        assert_false(is_valid_metric_name(bad), bad)
        assert_false(is_valid_label_name(bad), bad)
    assert_true(is_valid_label_name("_a"))
    assert_false(is_valid_label_name("__a"))
    assert_false(is_valid_label_name("a:b"))


def test_format_value() raises:
    var zero = Float64(0)
    assert_equal(format_value(0), "0")
    assert_equal(format_value(-3), "-3")
    assert_equal(format_value(0.1), "0.1")
    assert_equal(format_value(1e-7), "1e-07")
    assert_equal(format_value(1e21), "1e+21")
    assert_equal(format_value(1 / zero), "+Inf")
    assert_equal(format_value(-1 / zero), "-Inf")
    assert_equal(format_value(zero / zero), "NaN")


def test_escaping() raises:
    var r = Registry()
    var g = GaugeVec["l"]("g", 'back\\slash\nnew "line"', registry=r)
    g.labels('a\\b\nc"d é 日本').set(1)
    assert_equal(
        r.expose(),
        (
            '# HELP g back\\\\slash\\nnew "line"\n# TYPE g gauge\n'
            'g{l="a\\\\b\\nc\\"d é 日本"} 1\n'
        ),
    )


def test_namespace() raises:
    var r = Registry()
    _ = Counter("c", "Help.", namespace="app", subsystem="db", registry=r)
    assert_true("app_db_c 0\n" in r.expose())


def test_invalid_name() raises:
    with assert_raises(error=MetricError(.invalid_name, "bad-name")):
        _ = Counter("bad-name", "Help.", registry=.none)


def test_duplicates() raises:
    var r = Registry()
    _ = Histogram("h", "Help.", registry=r)
    with assert_raises(error=MetricError(.already_registered, "h")):
        _ = Counter("h", "Help.", registry=r)
    # Would produce the same samples as the histogram.
    with assert_raises(error=MetricError(.already_registered, "h_count")):
        _ = Counter("h_count", "Help.", registry=r)
    # OpenMetrics would name both families "a".
    _ = Counter("a_total", "Help.", registry=r)
    with assert_raises(error=MetricError(.already_registered, "a")):
        _ = Gauge("a", "Help.", registry=r)
    assert_true(r.unregister("h"))
    assert_false(r.unregister("h"))
    _ = Counter("h", "Help.", registry=r)


def test_one_collector_in_two_registries() raises:
    var a = Registry()
    var b = Registry()
    var c = Counter("c", "Help.", registry=a)
    b.register(c)
    c.inc()
    assert_equal(a.expose(), b.expose())


def test_default_registry() raises:
    var c = Counter("default_total", "Help.")
    c.inc()
    var text = default_registry().expose()
    assert_true("default_total 1\n" in text)
    assert_true("process_cpu_seconds_total" in text)
    assert_true(default_registry().unregister("process_cpu_seconds_total"))
    assert_false("process_" in default_registry().expose())


struct Queue(Collector, ImplicitlyCopyable):
    var registry: Registry

    def __init__(out self, registry: Registry):
        self.registry = registry

    def describe(self) -> List[String]:
        return ["queue_depth"]

    def collect(self) -> List[MetricFamily]:
        # Using the registry during a scrape must not deadlock.
        _ = self.registry.unregister("missing")
        var family = MetricFamily("queue_depth", "Jobs waiting.", .gauge)
        family.add(12, [Label("queue", "email")])
        return [family^]


def test_custom_collector() raises:
    var r = Registry()
    r.register(Queue(r))
    _ = Counter("a_total", "Help.", registry=r)
    var text = r.expose()
    assert_true('queue_depth{queue="email"} 12\n' in text)
    # Sorted by name, not by registration.
    assert_true(text.find("a_total").value() < text.find("queue_depth").value())
    _ = r.unregister("queue_depth")  # Breaks the reference cycle.


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
