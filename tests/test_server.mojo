from std.experimental.net.blocking import TCPStream
from std.io import IOError
from std.net import Ipv4Addr, SocketAddrV4
from std.testing import TestSuite, assert_equal, assert_raises, assert_true
from std.time import perf_counter_ns

from observe import Counter, MetricsServer, Registry


def _is_address_in_use(error: IOError) -> Bool:
    return error.kind() == .address_in_use


def _is_refused(error: IOError) -> Bool:
    return error.kind() == .connection_refused


def _request(port: UInt16, text: String) raises IOError -> String:
    var stream = TCPStream(connect=.v4(SocketAddrV4(Ipv4Addr.localhost, port)))
    stream.write_all(text.as_bytes())
    var out = List[Byte]()
    var buffer = List[Byte](length=4096, fill=0)
    while True:
        var n = stream.read(buffer)
        if n == 0:
            break
        for i in range(n):
            out.append(buffer[i])
    return String(from_utf8_lossy=out)


def _get(
    port: UInt16, target: String, method: String = "GET"
) raises IOError -> String:
    return _request(
        port, String(method, " ", target, " HTTP/1.1\r\nHost: x\r\n\r\n")
    )


def test_server() raises:
    var r = Registry()
    var c = Counter("c_total", "Help.", registry=r)
    var server = MetricsServer(port=0, host=.localhost, registry=r)
    var port = server.port()
    c.inc(41)
    c.inc()

    var ok = _get(port, "/metrics")
    assert_true(ok.startswith("HTTP/1.1 200 OK\r\n"), ok)
    assert_true("Content-Type: text/plain; version=0.0.4" in ok)
    assert_true(ok.endswith("\r\n\r\n" + r.expose()), ok)
    assert_true("c_total 42\n" in _get(port, "/metrics?x=1"))

    var openmetrics = _request(
        port,
        (
            "GET /metrics HTTP/1.1\r\nHost: x\r\nACCEPT:"
            " application/openmetrics-text;version=1.0.0;q=0.5,*/*;q=0.1\r\n\r\n"
        ),
    )
    assert_true("Content-Type: application/openmetrics-text" in openmetrics)
    assert_true(openmetrics.endswith("c_total 42\n# EOF\n"), openmetrics)

    var head = _get(port, "/metrics", "HEAD")
    assert_true(head.startswith("HTTP/1.1 200 OK\r\n"))
    assert_true(head.endswith("\r\n\r\n"))

    assert_true(_get(port, "/").startswith("HTTP/1.1 404 "))
    assert_true(_get(port, "/metrics", "POST").startswith("HTTP/1.1 405 "))
    assert_true(_request(port, "nonsense\r\n\r\n").startswith("HTTP/1.1 400 "))
    # Too long: the server hangs up, and then serves the next client.
    try:
        assert_equal(_request(port, "x" * 20000), "")
    except:
        pass
    assert_true("c_total 42\n" in _get(port, "/metrics"))

    with assert_raises(check=_is_address_in_use):
        _ = MetricsServer(port=port, host=.localhost, registry=r)

    server^.stop()
    with assert_raises(check=_is_refused):
        _ = _get(port, "/metrics")


def test_server_outlives_its_handle() raises:
    var port = MetricsServer(port=0, host=.localhost, registry=.none).port()
    assert_true(_get(port, "/metrics").startswith("HTTP/1.1 200 OK\r\n"))


def _connect(port: UInt16) raises IOError -> TCPStream:
    return TCPStream(connect=.v4(SocketAddrV4(Ipv4Addr.localhost, port)))


def test_slow_clients_hold_up_no_others() raises:
    var server = MetricsServer(port=0, host=.localhost, registry=.none)
    var port = server.port()
    # One says nothing, and one stops halfway.
    var silent = _connect(port)
    var halfway = _connect(port)
    halfway.write_all("GET /metrics HTTP/1.1\r\nHost:".as_bytes())
    var start = perf_counter_ns()
    for _ in range(20):
        assert_true(_get(port, "/metrics").startswith("HTTP/1.1 200 OK\r\n"))
    assert_true(perf_counter_ns() - start < 3_000_000_000)

    # The slow one still gets its answer.
    halfway.write_all(" x\r\n\r\n".as_bytes())
    var buffer = List[Byte](length=15, fill=0)
    assert_equal(halfway.read(buffer), 15)
    assert_equal(String(from_utf8_lossy=buffer), "HTTP/1.1 200 OK")

    # Stopping doesn't wait for the silent one's 5 seconds.
    start = perf_counter_ns()
    server^.stop()
    assert_true(perf_counter_ns() - start < 3_000_000_000)
    assert_equal(silent.read(buffer), 0)


def test_more_clients_than_threads() raises:
    var server = MetricsServer(port=0, host=.localhost, registry=.none)
    var port = server.port()
    var silent = List[TCPStream]()
    for _ in range(70):
        silent.append(_connect(port))
    # This one queues until the silent ones run out of time.
    assert_true(_get(port, "/metrics").startswith("HTTP/1.1 200 OK\r\n"))
    _ = silent^
    server^.stop()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
