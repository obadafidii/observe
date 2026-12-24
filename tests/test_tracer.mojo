from std.experimental.net.blocking import TCPListener
from std.ffi import c_int, external_call
from std.memory import Pointer
from std.net import Ipv4Addr, SocketAddrV4
from std.os import setenv, unsetenv
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)
from std.time import sleep

from observe import TraceContext, TraceError, Tracer

comptime _ok = 'HTTP/1.1 200 OK\r\n\r\n{"partialSuccess":{}}'


struct Collector(Movable):
    """A pretend collector, which answers when a test tells it to."""

    var listener: TCPListener
    var last_request: String

    def __init__(out self) raises:
        self.listener = TCPListener(
            bind=.v4(SocketAddrV4(Ipv4Addr.localhost, 0))
        )
        self.last_request = ""

    def url(self) raises -> String:
        return String("http://127.0.0.1:", self.listener.local_addr().port())

    def answer(self, response: String = _ok) raises -> String:
        """Waits for a request, answers it, and returns it."""
        var stream, _ = self.listener.accept()
        var request = String()
        var buffer = List[Byte](length=4096, fill=0)
        while not request.endswith("]}]}]}"):
            var n = stream.read(buffer)
            assert_true(n > 0, request)
            request.write(String(from_utf8_lossy=Span(buffer)[:n]))
        stream.write_all(response.as_bytes())
        return request^


def _after(text: String, name: String) raises -> String:
    """Returns the string value of the first JSON field called `name`."""
    var key = String(t'"{name}":"')
    guard case .some(start) = text.find(key) else:
        raise Error("no ", name, " in ", text)
    var rest = text[byte = start + key.byte_length() :]
    return String(rest.split('"')[0])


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
    assert_equal(_after(child, "parentSpanId"), context.span_id())
    assert_equal(_after(parent, "spanId"), context.span_id())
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
    var nanos = Int(_after(child, "endTimeUnixNano")) - Int(
        _after(child, "startTimeUnixNano")
    )
    assert_true(nanos >= 2_000_000 and nanos < 1_000_000_000, String(nanos))
    assert_false("status" in body)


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
    assert_equal(_after(body, "traceId"), trace)
    assert_equal(_after(body, "parentSpanId"), caller)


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
    assert_equal(
        _after(collector.answer(), "traceId"), _after(first, "traceId")
    )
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
