"""A small HTTP/1.1 client, for sending metrics and traces."""

from std.experimental.net.blocking import TCPStream
from std.io import IOError
from std.net import SocketAddr

from ._net import ReceiveTimeout, SendTimeout, resolve

comptime _timeout_seconds = 10
comptime _max_response_bytes = 64 * 1024


enum HttpErrorKind(Equatable, ImplicitlyCopyable):
    """Why a request failed."""

    case invalid_url
    case connection


@fieldwise_init
struct HttpError(Copyable, Writable):
    """A request got no answer."""

    var kind: HttpErrorKind
    var detail: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.detail)


@fieldwise_init
struct HttpResponse(Copyable):
    var status: Int
    var body: String


struct HttpEndpoint(Copyable):
    """The base URL of a server."""

    var _host: String
    var _port: UInt16
    var _host_header: String
    var _prefix: String
    """The URL's path, without a slash at the end."""

    def __init__(out self, url: String) raises HttpError:
        """Parses an `http` URL, whose `http://` is optional.

        Raises:
            If the URL isn't valid, or needs TLS.
        """
        if url.startswith("https://"):
            raise HttpError(
                .invalid_url,
                String(t"'{url}' needs TLS, which isn't supported"),
            )
        var rest = String(url.removeprefix("http://"))
        for c in rest.as_bytes():
            if (
                c <= 32
                or c >= 127
                or c
                in (
                    Byte(ord("?")),
                    Byte(ord("#")),
                    Byte(ord("@")),
                )
            ):
                raise HttpError(.invalid_url, url)
        var authority = rest
        self._prefix = ""
        if case .some(i) = rest.find("/"):
            authority = String(rest[byte=:i])
            self._prefix = String(rest[byte=i:].rstrip("/"))
        self._host_header = authority
        self._host = authority
        self._port = 80
        # The colons of an IPv6 address are inside brackets.
        var colon = authority.rfind(":").or_else(-1)
        if colon > authority.rfind("]").or_else(-1):
            self._host = String(authority[byte=:colon])
            self._port = _parse_port(authority[byte = colon + 1 :])
            if self._port == 0:
                raise HttpError(.invalid_url, url)
        if self._host.startswith("[") and self._host.endswith("]"):
            var address = String(self._host.removeprefix("[").removesuffix("]"))
            self._host = address^
        if self._host.byte_length() == 0:
            raise HttpError(.invalid_url, url)

    def send(
        self,
        method: StaticString,
        path: String,
        body: Span[Byte, _],
        *,
        content_type: StaticString,
        authorization: String = "",
    ) raises HttpError -> HttpResponse:
        """Sends a request to a path below the URL, and returns the answer,
        whatever its status is.

        Raises:
            If the server can't be reached, or its answer isn't HTTP.
        """
        var head = String(
            method,
            " ",
            self._prefix,
            path,
            " HTTP/1.1\r\nHost: ",
            self._host_header,
            "\r\nContent-Type: ",
            content_type,
            "\r\nContent-Length: ",
            len(body),
            "\r\nConnection: close\r\n",
        )
        if authorization.byte_length() > 0:
            head.write("Authorization: ", authorization, "\r\n")
        head.write("\r\n")

        var addresses = resolve(self._host, self._port)
        if len(addresses) == 0:
            raise HttpError(
                .connection, String(t"cannot find host '{self._host}'")
            )
        var response: String
        try:
            response = _exchange(addresses, head, body)
        except error:
            raise HttpError(.connection, String(error))
        return _parse_response(response)


def _exchange(
    addresses: List[SocketAddr], head: String, body: Span[Byte, _]
) raises IOError -> String:
    """Sends a request, and returns the whole response."""
    var stream = _connect(addresses)
    stream.set_option[ReceiveTimeout](_timeout_seconds)
    stream.set_option[SendTimeout](_timeout_seconds)
    stream.write_all(head.as_bytes())
    stream.write_all(body)
    var response = List[Byte]()
    var buffer = List[Byte](length=4096, fill=0)
    while len(response) < _max_response_bytes:
        var n = stream.read(buffer)
        if n == 0:
            break
        response.extend(Span(buffer)[:n])
    return String(from_utf8_lossy=response)


def _connect(addresses: List[SocketAddr]) raises IOError -> TCPStream:
    """Connects to the first address that accepts."""
    var last = len(addresses) - 1
    for i in range(last):
        try:
            return TCPStream(connect=addresses[i])
        except:
            pass  # Try the next one.
    return TCPStream(connect=addresses[last])


def _parse_port(text: StringSpan) -> UInt16:
    """Returns a port number, or 0 if `text` isn't one."""
    try:
        var port = Int(text)
        return UInt16(port) if port > 0 and port < 65536 else 0
    except:
        return 0


def _parse_response(response: String) raises HttpError -> HttpResponse:
    var parts = response.split(" ", 2)
    if len(parts) < 2 or not parts[0].startswith("HTTP/1."):
        raise HttpError(.connection, "it sent an invalid response")
    var status: Int
    try:
        status = Int(parts[1])
    except:
        raise HttpError(.connection, "it sent an invalid response")
    var body = String()
    if case .some(end) = response.find("\r\n\r\n"):
        body = String(response[byte = end + 4 :].strip())
    return HttpResponse(status, body^)
