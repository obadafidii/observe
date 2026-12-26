from std.ffi import c_int, external_call
from std.memory import Pointer
from std.os import setenv, unsetenv
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)
from std.time import sleep

from collector import Collector, after
from observe import TraceContext, TraceError, Tracer


def test_spans() raises:
    var collector = Collector()
    var tracer = Tracer('sh"op', endpoint=collector.url() + "/base/")
    var context: TraceContext
    with tracer.span("POST /orders") as request:
        context = request.context()
        with request.child("SELECT", kind=.client) as query:
            sleep(0.002)
            query.set("rows", 3)
        request.set("a", 1)
        request.set("a", 'x"y')
        request.set("float", 2.5)
        request.set("yes", True)
        request.set("big", UInt64.max)

    var body = collector.answer()
    assert_true(tracer.flush())
    assert_true(body.startswith("POST /base/v1/traces HTTP/1.1\r\n"), body)
    assert_true("Content-Type: application/json\r\n" in body)
    assert_true('"service.name","value":{"stringValue":"sh\\"op"}' in body)
    assert_equal(body.count('"traceId":"' + context.trace_id() + '"'), 2)

    # The child ended first.
    var spans = body.split('{"traceId"')
    var child = String(spans[1])
    var parent = String(spans[2])
    assert_equal(after(child, "parentSpanId"), context.span_id())
    assert_equal(after(parent, "spanId"), context.span_id())
    assert_false("parentSpanId" in parent)
    assert_true('"name":"SELECT","kind":3' in child, child)
    assert_true('"name":"POST /orders","kind":2' in parent, parent)
    assert_true('{"key":"rows","value":{"intValue":"3"}}' in child)
    assert_true(
        '"attributes":[{"key":"a","value":{"stringValue":"x\\"y"}},'
        '{"key":"float","value":{"doubleValue":2.5}},'
        '{"key":"yes","value":{"boolValue":true}},'
        '{"key":"big","value":{"stringValue":"18446744073709551615"}}]'
        in parent,
        parent,
    )
    var nanos = Int(after(child, "endTimeUnixNano")) - Int(
        after(child, "startTimeUnixNano")
    )
    assert_true(nanos >= 2_000_000 and nanos < 1_000_000_000, String(nanos))
    assert_false("status" in body)


def test_events_and_links() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    var sender = TraceContext()
    var span = tracer.span("job")
    sleep(0.002)
    span.event("plain")
    span.event('re"try', attempt=2, reason="timeout")
    # The header names the sender's span, and so does its context.
    span.link(traceparent=sender.traceparent())
    span.link(sender, position=1)
    span.link(traceparent="")
    span.link(traceparent="nonsense")
    span.end()
    span.event("late")
    span.link(sender)
    var body = collector.answer()
    assert_true(tracer.flush())
    assert_true(
        ',"name":"plain"},{"timeUnixNano":"' in body,
        body,
    )
    assert_true(
        '"name":"re\\"try","attributes":[{"key":"attempt","value":{"intValue":'
        '"2"}},{"key":"reason","value":{"stringValue":"timeout"}}]}]'
        in body,
        body,
    )
    var target = String(
        '{"traceId":"',
        sender.trace_id(),
        '","spanId":"',
        sender.span_id(),
        '"',
    )
    assert_true('"links":[' + target + "}," + target + ',"attributes"' in body)
    assert_equal(body.count(target), 2)
    assert_false("late" in body or "dropped" in body)
    var start = Int(after(body, "startTimeUnixNano"))
    var time = Int(after(body, "timeUnixNano"))
    assert_true(time - start >= 2_000_000)
    assert_true(time <= Int(after(body, "endTimeUnixNano")))


def test_too_many_events() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    with tracer.span("loop") as span:
        for _ in range(130):
            span.event("tick")
            span.link(span.context())
    var body = collector.answer()
    assert_true(tracer.flush())
    assert_equal(body.count('"name":"tick"'), 128)
    assert_true('],"droppedEventsCount":2,"links":[' in body)
    assert_true('],"droppedLinksCount":2}' in body)


def test_failures() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    with assert_raises(contains="declined"):
        with tracer.span("pay"):
            raise Error("card declined")
    var span = tracer.span("ends once")
    span.fail("no")
    span.end()
    span.set("late", 1)
    span.end()
    var body = collector.answer()
    assert_true(tracer.flush())
    assert_equal(body.count("traceId"), 2)
    assert_true('"status":{"code":2,"message":"card declined"}' in body)
    assert_true('"status":{"code":2,"message":"no"}' in body)
    assert_false("late" in body)


def test_continues_a_trace() raises:
    comptime trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    comptime caller = "00f067aa0ba902b7"
    var collector = Collector()
    # The caller's choice wins over this service's.
    var tracer = Tracer("shop", endpoint=collector.url(), sample=0)
    tracer.span("a", traceparent="00-" + trace + "-" + caller + "-01").end()
    tracer.span("b", traceparent="00-" + trace + "-" + caller + "-00").end()
    tracer.span("c").end()
    var body = collector.answer()
    assert_true(tracer.flush())
    assert_equal(body.count("traceId"), 1)
    assert_true('"name":"a"' in body)
    assert_equal(after(body, "traceId"), trace)
    assert_equal(after(body, "parentSpanId"), caller)


def test_sample() raises:
    var tracer = Tracer("shop", endpoint="http://127.0.0.1:1", sample=0.25)
    var count = 0
    for _ in range(4000):
        var span = tracer.span("a")
        if span.context().is_sampled:
            count += 1
        # The whole trace is recorded, or none of it.
        assert_equal(
            span.child("b").context().is_sampled, span.context().is_sampled
        )
    assert_true(count > 800 and count < 1200, String(count))


def test_tries_again() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    tracer.span("a").end()
    var first = collector.answer("HTTP/1.1 503 Busy\r\n\r\n")
    assert_false(tracer.flush(timeout=0.01))
    assert_equal(after(collector.answer(), "traceId"), after(first, "traceId"))
    assert_true(tracer.flush())
    assert_equal(tracer.dropped_spans(), 0)


def test_gives_up_when_rejected() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    tracer.span("a").end()
    _ = collector.answer("HTTP/1.1 400 Bad Request\r\n\r\nno")
    sleep(0.1)
    assert_equal(tracer.dropped_spans(), 1)
    tracer.span("b").end()
    _ = collector.answer()
    assert_true(tracer.flush())


def test_collector_closes_late() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    tracer.span("a").end()
    var stream, _ = collector.listener.accept()
    stream.write_all(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".as_bytes()
    )
    # The answer is complete, so the open connection doesn't matter.
    assert_true(tracer.flush(timeout=5))
    _ = stream^


def test_collector_answers_too_slowly() raises:
    var collector = Collector()
    var tracer = Tracer("shop", endpoint=collector.url())
    tracer.span("a").end()
    var stream, _ = collector.listener.accept()
    stream.write_all("HTTP/1.1 200 OK\r\n".as_bytes())
    with assert_raises():
        # A byte each half second, until the tracer closes the connection.
        for _ in range(30):
            stream.write_all("x".as_bytes())
            sleep(0.5)
    # It sends the span again.
    _ = collector.answer()
    assert_true(tracer.flush())


def test_limits_what_waits() raises:
    # Nothing listens on this port.
    var tracer = Tracer("shop", endpoint="http://127.0.0.1:1")
    for _ in range(20_000):
        tracer.span("a").end()
    assert_true(tracer.dropped_spans() >= 20_000 - 2 * 8192)
    assert_false(tracer.flush(timeout=0.01))


comptime Raw = Pointer[NoneType, MutUntrackedOrigin]


def _answer_once(raw: Raw) abi("C") -> Optional[Raw]:
    # SAFETY: The test uses the collector again after it joins the thread.
    ref collector = raw.unsafe_bitcast[Collector]()[]
    try:
        collector.last_request = collector.answer()
    except:
        pass
    return None


def test_sends_the_last_spans_without_flushing() raises:
    var collector = Collector()
    var thread = 0
    var status = external_call["pthread_create", c_int](
        Pointer(to=thread), Int(0), _answer_once, Pointer(to=collector)
    )
    assert_equal(status, 0)
    Tracer("shop", endpoint=collector.url()).span("last").end()
    _ = external_call["pthread_join", c_int](thread, Int(0))
    assert_true('"name":"last"' in collector.last_request)


def _is_url_error(error: TraceError) -> Bool:
    return error.kind == .invalid_url


def _is_sample_error(error: TraceError) -> Bool:
    return error.kind == .invalid_sample


def test_settings() raises:
    with assert_raises(check=_is_url_error):
        _ = Tracer("shop", endpoint="https://x y")
    with assert_raises(check=_is_sample_error):
        _ = Tracer("shop", sample=1.5)
    with assert_raises(check=_is_sample_error):
        _ = Tracer("shop", sample=Float64(0) / Float64(0))
    var collector = Collector()
    _ = setenv("OTEL_EXPORTER_OTLP_ENDPOINT", collector.url())
    var tracer = Tracer("shop")
    _ = unsetenv("OTEL_EXPORTER_OTLP_ENDPOINT")
    tracer.span("a").end()
    assert_true("POST /v1/traces " in collector.answer())
    assert_true(tracer.flush())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
