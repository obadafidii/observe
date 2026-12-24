from std.ffi import c_int, external_call
from std.memory import Pointer
from std.testing import TestSuite, assert_equal, assert_true

from mojoorb import (
    Counter,
    CounterVec,
    Gauge,
    Histogram,
    Label,
    NativeHistogram,
    Registry,
)

comptime thread_count = 8
comptime rounds = 20_000


struct Shared(Movable):
    var counter: Counter
    var gauge: Gauge
    var histogram: Histogram
    var native: NativeHistogram
    var vec: CounterVec["worker"]

    def __init__(out self, registry: Registry) raises:
        self.counter = Counter("c_total", "Help.", registry=registry)
        self.gauge = Gauge("g", "Help.", registry=registry)
        self.histogram = Histogram("h", "Help.", registry=registry)
        self.native = NativeHistogram(
            "n", "Help.", max_buckets=20, registry=registry
        )
        self.vec = CounterVec["worker"]("v_total", "Help.", registry=registry)


comptime Raw = Pointer[NoneType, MutUntrackedOrigin]


def _work(raw: Raw) abi("C") -> Optional[Raw]:
    # SAFETY: The test uses `shared` again after it joins the threads.
    ref shared = raw.unsafe_bitcast[Shared]()[]
    for i in range(rounds):
        shared.counter.inc()
        try:
            shared.counter.inc(0.5)
            if i % 100 == 0:
                shared.counter.inc(0, exemplar=[Label("id", String(i))])
                shared.histogram.observe(1, exemplar=[Label("id", String(i))])
                shared.native.observe(1, exemplar=[Label("id", String(i))])
        except:
            pass
        shared.gauge.inc(2)
        shared.gauge.dec()
        shared.histogram.observe(0.03)
        shared.native.observe(Float64(i + 1))
        shared.vec.labels(i % 7).inc()
    return None


def test_concurrent_updates_and_scrapes() raises:
    var registry = Registry()
    var shared = Shared(registry)
    var threads = List[Int]()
    for _ in range(thread_count):
        var id = 0
        var error = external_call["pthread_create", c_int](
            Pointer(to=id), Int(0), _work, Pointer(to=shared)
        )
        assert_equal(error, 0)
        threads.append(id)

    for _ in range(200):
        for family in registry.gather():
            if family.name == "h":
                ref metric = family.metrics[0]
                var last = len(metric.buckets) - 1
                assert_equal(metric.buckets[last].count, metric.count)
            elif family.name == "n":
                ref metric = family.metrics[0]
                var total = UInt64(0)
                for bucket in metric.native.value().positive:
                    total += bucket.count
                assert_equal(total, metric.count)
        _ = registry.encode(.openmetrics)
        _ = registry.encode(.protobuf)
    for id in threads:
        _ = external_call["pthread_join", c_int](id, Int(0))

    var total = thread_count * rounds
    assert_equal(shared.counter.value(), Float64(total) * 1.5)
    assert_equal(shared.gauge.value(), Float64(total))
    var with_exemplars = UInt64(total + total // 100)
    assert_equal(shared.histogram.count(), with_exemplars)
    assert_equal(shared.native.count(), with_exemplars)
    var by_worker = Float64(0)
    for i in range(7):
        by_worker += shared.vec.labels(i).value()
    assert_equal(by_worker, Float64(total))
    assert_equal(len(shared.vec.collect()[0].metrics), 7)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
