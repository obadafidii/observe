from std.os import setenv, unsetenv
from std.testing import TestSuite, assert_equal, assert_false, assert_raises
from std.testing import assert_true

from observe import OtlpError, PushError, Pusher, TraceError, Tracer
from observe._http import HttpEndpoint, HttpError
from observe._otlp import OtlpClient


def _is_header_error(error: HttpError) -> Bool:
    return error.kind == .invalid_header


def _is_otlp_header_error(error: OtlpError) -> Bool:
    return error.kind == .invalid_header


def _is_push_header_error(error: PushError) -> Bool:
    return error.kind == .invalid_header


def _is_trace_header_error(error: TraceError) -> Bool:
    return error.kind == .invalid_header


def test_https_urls() raises:
    var plain = HttpEndpoint("example.com")
    assert_false(plain._is_encrypted)
    assert_equal(plain._port, 80)
    var tls = HttpEndpoint("https://example.com/otlp/")
    assert_true(tls._is_encrypted)
    assert_equal(tls._host, "example.com")
    assert_equal(tls._port, 443)
    assert_equal(tls._prefix, "/otlp")
    assert_equal(HttpEndpoint("https://example.com:4318")._port, 4318)


def test_rejects_bad_headers() raises:
    var endpoint = HttpEndpoint("example.com")
    for name in ["", "a b", "a:b", "a\r\nb", "é", "Host", "content-length"]:
        with assert_raises(check=_is_header_error):
            endpoint.add_header(name, "x")
    # A line break would let the value add headers of its own.
    for value in ["a\r\nb: c", "a\nb", "a\x00b"]:
        try:
            endpoint.add_header("X-Key", value)
            raise Error("accepted a bad value")
        except error:
            # The value can be a secret.
            assert_equal(
                String(error), "the value of the header 'X-Key' isn't valid"
            )
    assert_equal(endpoint._headers, "")
    endpoint.add_header("X-Key", "a b\t=é")
    assert_equal(endpoint._headers, "X-Key: a b\t=é\r\n")


def test_headers_from_the_environment() raises:
    comptime variable = "OTEL_EXPORTER_OTLP_HEADERS"
    _ = setenv(variable, " Authorization=Basic%20YTpi== , x-id = 1%2C2%,,")
    var client = OtlpClient(.logs, "shop", "example.com", {})
    assert_equal(
        client._endpoint._headers,
        "Authorization: Basic YTpi==\r\nx-id: 1,2%\r\n",
    )
    for bad in ["key", "a b=c", "a=b%0d%0ac"]:
        _ = setenv(variable, bad)
        with assert_raises(check=_is_otlp_header_error):
            _ = OtlpClient(.logs, "shop", "example.com", {})
    _ = unsetenv(variable)


def test_pusher_headers() raises:
    var pusher = Pusher("https://example.com", job="j", registry=.none)
    pusher.basic_auth("user", "pass")
    pusher.set_header("X-Scope-OrgID", "7")
    assert_equal(
        pusher._endpoint._headers,
        "Authorization: Basic dXNlcjpwYXNz\r\nX-Scope-OrgID: 7\r\n",
    )
    with assert_raises(check=_is_push_header_error):
        pusher.set_header("authorization", "Bearer x")
    with assert_raises(check=_is_push_header_error):
        pusher.set_header("X", "a\nb")


def test_tracer_headers() raises:
    comptime variable = "OTEL_EXPORTER_OTLP_HEADERS"
    with assert_raises(check=_is_trace_header_error):
        _ = Tracer("shop", headers={"X": "a\nb"})
    _ = setenv(variable, "nonsense")
    with assert_raises(check=_is_trace_header_error):
        _ = Tracer("shop")
    # The ones in the code win.
    _ = Tracer("shop", headers={"X": "a"})
    _ = unsetenv(variable)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
