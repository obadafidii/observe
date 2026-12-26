"""A small HTTP/1.1 client, for sending metrics and traces."""

from std.experimental.net.blocking import TCPSocket, TCPStream
from std.io import IOError
from std.net import SocketAddr
from std.time import perf_counter_ns

from ._net import ConnectTimeout, ReceiveTimeout, SendTimeout, resolve
from ._tls import Stream, TlsStream

comptime _timeout_seconds = 10
"""How long to wait for a connection, and then for the whole answer."""
comptime _max_response_bytes = 64 * 1024


enum HttpErrorKind(Equatable, ImplicitlyCopyable):
    """Why a request failed."""

    case invalid_url
    case invalid_header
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
    """The base URL of a server, and the headers to send to it."""

    var _is_encrypted: Bool
    var _host: String
    var _port: UInt16
    var _host_header: String
    var _prefix: String
    """The URL's path, without a slash at the end."""
    var _headers: String
    """The lines of the added headers."""

    def __init__(out self, url: String) raises HttpError:
        """Parses an `http` or `https` URL. Without either, it's `http`.

        Raises:
            If the URL isn't valid.
        """
        self._is_encrypted = url.startswith("https://")
        self._headers = ""
        var rest = String(
            url.removeprefix("https://" if self._is_encrypted else "http://")
        )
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
        self._port = 443 if self._is_encrypted else 80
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

    def add_header(mut self, name: String, value: String) raises HttpError:
        """Adds a header to every request.

        Raises:
            If the name or value isn't valid, or this client sets the header
            itself. The error never holds the value, which can be a secret.
        """
        if not _is_header_name(name):
            raise HttpError(
                .invalid_header, String(t"invalid header name '{name}'")
            )
        match name.lower():
            case (
                "host"
                | "connection"
                | "content-length"
                | "content-type"
                | "transfer-encoding"
            ):
                raise HttpError(
                    .invalid_header, String(t"the header '{name}' can't be set")
                )
            case _:
                pass
        for c in value.as_bytes():
            if (c < 32 and c != 9) or c == 127:
                raise HttpError(
                    .invalid_header,
                    String(t"the value of the header '{name}' isn't valid"),
                )
        self._headers.write(name, ": ", value, "\r\n")

    def send(
        self,
        method: StaticString,
        path: String,
        body: Span[Byte, _],
        *,
        content_type: StaticString,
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
            self._headers,
        )
        head.write("\r\n")

        var addresses = resolve(self._host, self._port)
        if len(addresses) == 0:
            raise HttpError(
                .connection, String(t"cannot find host '{self._host}'")
            )
        var response: String
        var start = perf_counter_ns()
        try:
            var stream = _connect(addresses)
            if self._is_encrypted:
                response = _exchange(TlsStream(stream^, self._host), head, body)
            else:
                response = _exchange(_PlainStream(stream^), head, body)
        except error:
            # The system's own words for this are "Resource temporarily
            # unavailable" or "Operation now in progress".
            if perf_counter_ns() - start >= _timeout_seconds * 1_000_000_000:
                raise HttpError(
                    .connection,
                    String(t"no answer after {_timeout_seconds} seconds"),
                )
            raise HttpError(.connection, String(error))
        return _parse_response(response)


@fieldwise_init
struct _PlainStream(Stream):
    var stream: TCPStream

    def write_all(self, bytes: Span[Byte, _]) raises:
        self.stream.write_all(bytes)

    def read(self, buffer: MutSpan[Byte, _]) raises -> Int:
        return self.stream.read(buffer)


def _exchange(
    var stream: Some[Stream], head: String, body: Span[Byte, _]
) raises -> String:
    """Sends a request, and returns the whole response."""
    stream.write_all(head.as_bytes())
    stream.write_all(body)
    var response = List[Byte]()
    var buffer = List[Byte](length=4096, fill=0)
    # The socket's timeout is for each read, so it never ends an answer that
    # comes one byte at a time.
    var deadline = perf_counter_ns() + _timeout_seconds * 1_000_000_000
    while len(response) < _max_response_bytes:
        var n = stream.read(buffer)
        if n == 0:
            break
        response.extend(Span(buffer)[:n])
        if _is_complete(String(from_utf8_lossy=response)):
            break
        if perf_counter_ns() > deadline:
            raise Error("the answer takes too long")
    return String(from_utf8_lossy=response)


def _is_complete(response: String) -> Bool:
    """Returns whether a response has all the bytes that its `Content-Length`
    promises. Without that header, it ends when the server closes the
    connection:
    https://www.rfc-editor.org/rfc/rfc9112#section-6.3
    """
    guard case .some(end) = response.find("\r\n\r\n") else:
        return False
    var body_length = response.byte_length() - (end + 4)
    for line in response[byte=:end].split("\r\n"):
        var parts = line.split(":", 1)
        if len(parts) == 2 and parts[0].lower() == "content-length":
            try:
                return body_length >= Int(parts[1].strip())
            except:
                return False
    return False


def _connect(addresses: List[SocketAddr]) raises IOError -> TCPStream:
    """Connects to the first address that accepts."""
    var last = len(addresses) - 1
    for i in range(last):
        try:
            return _connect_to(addresses[i])
        except:
            pass  # Try the next one.
    return _connect_to(addresses[last])


def _connect_to(address: SocketAddr) raises IOError -> TCPStream:
    var socket = _new_socket(address)
    socket.set_option[ConnectTimeout](_timeout_seconds)
    socket.set_option[ReceiveTimeout](_timeout_seconds)
    socket.set_option[SendTimeout](_timeout_seconds)
    return socket^.connect(address)


def _new_socket(address: SocketAddr) raises IOError -> TCPSocket:
    match address:
        case .v4(_):
            return TCPSocket.v4()
        case .v6(_):
            return TCPSocket.v6()


def _is_header_name(name: String) -> Bool:
    """Returns whether HTTP allows a name for a header."""
    if name.byte_length() == 0:
        return False
    for c in name.as_bytes():
        var is_valid = (
            (c >= Byte(ord("a")) and c <= Byte(ord("z")))
            or (c >= Byte(ord("A")) and c <= Byte(ord("Z")))
            or (c >= Byte(ord("0")) and c <= Byte(ord("9")))
            or chr(Int(c)) in "!#$%&'*+-.^_`|~"
        )
        if not is_valid:
            return False
    return True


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
