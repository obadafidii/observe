from std.testing import TestSuite, assert_equal, assert_raises, assert_true

from mojoorb import (
    GaugeVec,
    MetricsServer,
    PushError,
    Pusher,
    Registry,
)


def _is_url_error(error: PushError) -> Bool:
    return error.kind == .invalid_url


def _is_grouping_error(error: PushError) -> Bool:
    return error.kind == .invalid_grouping


def _is_connection_error(error: PushError) -> Bool:
    return error.kind == .connection


def _path(value: String) raises -> String:
    var pusher = Pusher("http://localhost:1", job="j", registry=None)
    pusher.group_by("l", value)
    return pusher._path()


def test_path() raises:
    assert_equal(_path("a-b_c.d~1"), "/metrics/job/j/l/a-b_c.d~1")
    assert_equal(_path("a b%é"), "/metrics/job/j/l/a%20b%25%C3%A9")
    assert_equal(_path("/var/tmp"), "/metrics/job/j/l@base64/L3Zhci90bXA")
    assert_equal(_path(""), "/metrics/job/j/l@base64/=")
    assert_equal(_path(".."), "/metrics/job/j/l@base64/Li4")
    # "+" and "/" become "-" and "_".
    assert_equal(_path("/~~??>"), "/metrics/job/j/l@base64/L35-Pz8-")


def _check_url(url: String, host: String, port: UInt16, prefix: String) raises:
    var pusher = Pusher(url, job="j", registry=None)
    assert_equal(pusher._endpoint._host, host)
    assert_equal(pusher._endpoint._port, port)
    assert_equal(pusher._endpoint._prefix, prefix)


def test_urls() raises:
    _check_url("http://gateway", "gateway", 80, "")
    _check_url("gateway:9091", "gateway", 9091, "")
    _check_url("http://10.0.0.1:9091/a/b/", "10.0.0.1", 9091, "/a/b")
    _check_url("http://[::1]:9091", "::1", 9091, "")
    _check_url("http://[::1]", "::1", 80, "")
    for bad in [
        "",
        "http://",
        "http://:9091",
        "http://h:0",
        "http://h:70000",
        "http://h:x",
        "http://user@h",
        "http://h/?q",
        "http://h\r\nX: y",
    ]:
        with assert_raises(check=_is_url_error):
            _ = Pusher(bad, job="j", registry=None)
    with assert_raises(check=_is_url_error):
        _ = Pusher("https://h", job="j", registry=None)
    with assert_raises(check=_is_grouping_error):
        _ = Pusher("http://h", job="", registry=None)


def test_grouping() raises:
    var r = Registry()
    var g = GaugeVec["instance"]("g", "Help.", registry=r)
    g.labels("a").set(1)
    var pusher = Pusher("http://localhost:1", job="j", registry=r)
    pusher.group_by("instance", "a")
    with assert_raises(check=_is_grouping_error):
        pusher.group_by("instance", "b")
    with assert_raises(check=_is_grouping_error):
        pusher.group_by("job", "b")
    with assert_raises(check=_is_grouping_error):
        pusher.group_by("a/b", "c")
    with assert_raises(
        error=PushError(.invalid_grouping, "g already has the label 'instance'")
    ):
        pusher.push()


def test_errors() raises:
    # Any server that isn't a Pushgateway will do.
    var server = MetricsServer(port=0, host=.localhost, registry=None)
    var url = String("http://localhost:", server.port())
    var pusher = Pusher(url, job="j", registry=None)
    var not_allowed = PushError(
        kind=.rejected, detail="Method not allowed", status=405
    )
    with assert_raises(error=not_allowed):
        pusher.push()
    with assert_raises(error=not_allowed):
        pusher.delete()
    server^.stop()
    with assert_raises(check=_is_connection_error):
        pusher.push()
    with assert_raises(check=_is_connection_error):
        Pusher("http://no-such-host.invalid", job="j", registry=None).push()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
