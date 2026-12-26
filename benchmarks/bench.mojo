"""Times the hot paths, as the best of 3 runs. Run with `pixi run bench`."""

from std.benchmark import keep
from std.ffi import c_int, external_call
from std.memory import Pointer
from std.time import perf_counter_ns

from observe import (
    Counter,
    CounterVec,
    Histogram,
    Logger,
    NativeHistogram,
    Registry,
    TraceContext,
    Tracer,
)

comptime rounds = 5_000_000


def _time(name: String, count: Int, f: Some[def(Int) -> None]):
    var best = Float64.max_finite
    for _ in range(3):
        var start = perf_counter_ns()
        for i in range(count):
            f(i)
        best = min(best, Float64(perf_counter_ns() - start) / Float64(count))
    print(name.ascii_ljust(36), round(best, 1), "ns")


comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]


def _increment(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `_time_two_threads` keeps the counter alive until they join.
    ref counter = raw.unsafe_bitcast[Counter]()[]
    for _ in range(rounds):
        counter.inc()
    return None


def _time_two_threads(counter: Counter):
    var shared = counter
    var best = Float64.max_finite
    for _ in range(3):
        var threads: Array[Int, 2] = [0, 0]
        var start = perf_counter_ns()
        for i in range(2):
            _ = external_call["pthread_create", c_int](
                Pointer(to=threads[i]), Int(0), _increment, Pointer(to=shared)
            )
        for i in range(2):
            _ = external_call["pthread_join", c_int](threads[i], Int(0))
        var elapsed = Float64(perf_counter_ns() - start)
        best = min(best, elapsed / Float64(2 * rounds))
    # The threads reach `shared` through a raw pointer, which doesn't keep it
    # alive.
    _ = shared^
    print("counter.inc(), 2 threads".ascii_ljust(36), round(best, 1), "ns")


def _record(tracer: Tracer):
    var span = tracer.span("GET /orders")
    span.set("http.request.method", "GET")
    span.set("http.response.status_code", 200)
    span.end()


def main() raises:
    var c = Counter("c", "Help.", registry=.none)
    _time("counter.inc()", rounds, lambda (i: Int) {imm} -> None: c.inc())
    _time_two_threads(c)
    keep(c.value())

    var h = Histogram("h", "Help.", registry=.none)
    _time(
        "histogram.observe(), 11 buckets",
        rounds,
        lambda (i: Int) {imm} -> None: h.observe(Float64(i & 15)),
    )
    keep(h.sum())

    var n = NativeHistogram("n", "Help.", registry=.none)
    _time(
        "native_histogram.observe()",
        rounds,
        lambda (i: Int) {imm} -> None: n.observe(Float64(i % 1000 + 1) / 100),
    )
    keep(n.sum())

    var v = CounterVec["method", "status"]("v", "Help.", registry=.none)
    _time(
        'vec.labels("GET", 200).inc()',
        rounds // 10,
        lambda (i: Int) {imm} -> None: v.labels("GET", 200).inc(),
    )

    _time(
        "TraceContext()",
        rounds // 10,
        lambda (i: Int) {imm} -> None: keep(TraceContext().is_sampled),
    )
    var tracer = Tracer("bench", endpoint="http://127.0.0.1:1")
    _time(
        "span with 2 attributes",
        8000,  # As many as can wait, so that none are dropped.
        lambda (i: Int) {imm} -> None: _record(tracer),
    )
    var unsampled = Tracer("bench", endpoint="http://127.0.0.1:1", sample=0)
    _time(
        "span with 2 attributes, not sampled",
        rounds // 10,
        lambda (i: Int) {imm} -> None: _record(unsampled),
    )
    var log = Logger("bench", path="/dev/null").with_trace(TraceContext())
    _time(
        "log.info(), 3 fields and a trace",
        rounds // 10,
        lambda (i: Int) {imm} -> None: log.info(
            "request served", method="GET", status=200, seconds=0.25
        ),
    )
    _time(
        "log.debug(), 1 field, not enabled",
        rounds // 10,
        lambda (i: Int) {imm} -> None: log.debug("request", method="GET"),
    )

    var r = Registry()
    var big = CounterVec["id"]("big", "Help.", registry=r)
    for i in range(10_000):
        big.labels(i).inc()
    _time(
        "scrape of 10,000 series",
        20,
        lambda (i: Int) {imm} -> None: keep(r.expose().byte_length()),
    )
