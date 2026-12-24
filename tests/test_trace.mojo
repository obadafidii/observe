from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_not_equal,
    assert_true,
)

from observe import Histogram, Registry, TraceContext

comptime trace_id = "4bf92f3577b34da6a3ce929d0e0e4736"
comptime caller = "00f067aa0ba902b7"
comptime header = "00-" + trace_id + "-" + caller + "-01"


def test_new_traces_differ() raises:
    var a = TraceContext()
    var b = TraceContext()
    assert_not_equal(a.trace_id(), b.trace_id())
    assert_equal(a.trace_id().byte_length(), 32)
    assert_equal(a.span_id().byte_length(), 16)
    assert_true(a.is_sampled)
    assert_true(TraceContext(is_sampled=False).traceparent().endswith("-00"))


def test_continues_a_trace() raises:
    var trace = TraceContext(traceparent=header)
    assert_equal(trace.trace_id(), trace_id)
    # The header's span is the caller's.
    assert_not_equal(trace.span_id(), caller)
    assert_true(trace.is_sampled)
    assert_equal(
        trace.traceparent(), String(t"00-{trace_id}-{trace.span_id()}-01")
    )
    var not_sampled = "00-" + trace_id + "-" + caller + "-02"
    assert_false(TraceContext(traceparent=not_sampled).is_sampled)
    # A later version can add more parts.
    var later = "01-" + trace_id + "-" + caller + "-01-more"
    assert_equal(TraceContext(traceparent=later).trace_id(), trace_id)


def test_invalid_headers_start_a_trace() raises:
    for bad in [
        "",
        "00",
        "ff-" + trace_id + "-" + caller + "-01",
        "0g-" + trace_id + "-" + caller + "-01",
        "00-" + trace_id.upper() + "-" + caller + "-01",
        "00-" + trace_id + "-" + caller + "-0x",
        "00-" + trace_id + "_" + caller + "-01",
        "00-" + trace_id + "-" + caller + "-01-more",
        "01-" + trace_id + "-" + caller + "-01more",
        "00-" + "0" * 32 + "-" + caller + "-01",
        "00-" + trace_id + "-" + "0" * 16 + "-01",
    ]:
        var trace = TraceContext(traceparent=bad)
        assert_not_equal(trace.trace_id(), trace_id, bad)
        assert_not_equal(trace.trace_id(), "0" * 32, bad)


def test_child() raises:
    var trace = TraceContext()
    var child = trace.child()
    assert_equal(child.trace_id(), trace.trace_id())
    assert_not_equal(child.span_id(), trace.span_id())


def test_exemplar() raises:
    var trace = TraceContext()
    var registry = Registry()
    var latency = Histogram("x_seconds", "Help.", registry=registry)
    latency.observe(1, exemplar=trace.exemplar())
    var body = String(from_utf8_lossy=registry.encode(.openmetrics))
    assert_true(String(t'trace_id="{trace.trace_id()}"') in body, body)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
