"""Serves metrics over HTTP."""

from std.atomic import Atomic
from std.experimental.net.blocking import TCPListener, TCPStream
from std.experimental.sync import Mutex
from std.ffi import ErrNo, c_int, external_call
from std.io import IOError
from std.memory import ArcPointer, OwnedPointer, Pointer
from std.net import Ipv4Addr, SocketAddrV4
from std.time import perf_counter_ns, sleep

from .._net import ReceiveTimeout, SendTimeout, accept
from .format import Format
from .registry import Registry, RegistryChoice

comptime _max_request_bytes = 16 * 1024
comptime _timeout_seconds = 5
comptime _max_connections = 64


struct _ServerState(Movable):
    """What the threads share. Pass it on as a `_StatePtr`: an argument of this
    type would promise the compiler that no other thread changes it."""

    var listener: TCPListener
    var registry: Registry
    var scrape_lock: Mutex[Bool]
    """Held while collecting, never while waiting for a client. A collector
    then doesn't have to expect two scrapes at once."""
    var _connections: Int32
    """How many clients there are. Only accessed atomically."""
    var _stopping: UInt32
    """Only accessed atomically."""

    def __init__(out self, var listener: TCPListener, registry: Registry):
        self.listener = listener^
        self.registry = registry
        self.scrape_lock = Mutex(False)  # The value is unused.
        self._connections = 0
        self._stopping = 0

    def is_stopping(self) -> Bool:
        return Atomic[UInt32].load(Pointer(to=self._stopping)) != 0

    def connection_count(self) -> Int32:
        return Atomic[Int32].load(Pointer(to=self._connections))

    def add_connections(mut self, count: Int32):
        _ = Atomic[Int32].fetch_add(Pointer(to=self._connections), count)

    def stop(mut self):
        Atomic[UInt32].store(Pointer(to=self._stopping), UInt32(1))


comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]
comptime _StatePtr = ArcPointer[_ServerState]


def _thread_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `MetricsServer` leaked this reference for the thread to own.
    var state = _StatePtr(
        unsafe_from_raw_pointer=raw.unsafe_bitcast[_StatePtr._inner_type]()
    )
    _serve(state)
    return None


struct _Connection(Movable):
    """A client, for the thread that answers it to own."""

    var state: _StatePtr
    var stream: TCPStream

    def __init__(out self, state: _StatePtr, var stream: TCPStream):
        self.state = state
        self.stream = stream^
        self.state[].add_connections(1)

    def answer(self):
        """Answers the request, unless the client is too slow or leaves."""
        try:
            _handle(self.stream, self.state)
        except:
            pass

    def __deinit__(deinit self):
        _ = self.stream^
        # Last, since `stop()` returns when there are no connections left.
        self.state[].add_connections(-1)


def _connection_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `_answer_on_thread` leaked this connection for the thread to own.
    var connection = OwnedPointer[_Connection](unsafe_from_opaque_pointer=raw)
    connection[].answer()
    return None


def _answer_on_thread(var connection: _Connection):
    """Answers a request on its own thread, so that a slow client holds up no
    others."""
    var raw = (
        OwnedPointer(connection^)
        .unsafe_take_allocation()
        .unsafe_leak()
        .unsafe_bitcast[NoneType]()
    )
    var thread = 0
    # SAFETY: The thread owns the connection, and drops it when it returns.
    var error = external_call["pthread_create", c_int](
        Pointer(to=thread), Int(0), _connection_main, raw
    )
    if error == 0:
        _ = external_call["pthread_detach", c_int](thread)
    else:
        # The system has no threads left, so do it here.
        _ = _connection_main(raw)


def _serve(state: _StatePtr):
    while not state[].is_stopping():
        if state[].connection_count() >= _max_connections:
            # New clients queue in the listener until one is done.
            sleep(0.01)
            continue
        try:
            var stream = accept(state[].listener)
            if state[].is_stopping():
                break
            _answer_on_thread(_Connection(state, stream^))
        except:
            # A client that went away, or no descriptors left. Pausing keeps
            # the second case from spinning.
            sleep(0.01)


def _handle(stream: TCPStream, state: _StatePtr) raises:
    stream.set_option[ReceiveTimeout](1)
    stream.set_option[SendTimeout](_timeout_seconds)

    guard case .some(request) = _read_head(stream, state) else:
        return
    var lines = request.split("\r\n")
    var parts = lines[0].split(" ")
    if len(parts) != 3 or not parts[2].startswith("HTTP/1."):
        _respond(stream, "400 Bad Request", "Bad request\n")
        return
    var method = String(parts[0])
    var path = String(parts[1].split("?")[0])
    if method != "GET" and method != "HEAD":
        _respond(
            stream,
            "405 Method Not Allowed",
            "Method not allowed\n",
            extra="Allow: GET, HEAD\r\n",
        )
    elif path == "/metrics":
        var format = Format.negotiate(_header(lines, "accept"))
        _respond_bytes(
            stream,
            "200 OK",
            _encode(state, format),
            content_type=format.content_type(),
            extra="Vary: Accept\r\n",
            head=method == "HEAD",
        )
    else:
        _respond(
            stream,
            "404 Not Found",
            "Not found. Metrics are at /metrics\n",
            head=method == "HEAD",
        )


def _encode(state: _StatePtr, format: Format) -> List[Byte]:
    var locked = state[].scrape_lock.lock()
    var body = state[].registry.encode(format)
    _ = locked^
    return body^


def _read_head(stream: TCPStream, state: _StatePtr) raises -> Optional[String]:
    """Reads a request up to the end of its headers, or returns `None` if the
    client is too slow, sends too much or leaves, or the server stops."""
    var deadline = perf_counter_ns() + _timeout_seconds * 1_000_000_000
    var head = List[Byte]()
    var buffer = List[Byte](length=2048, fill=0)
    while len(head) < _max_request_bytes:
        if perf_counter_ns() > deadline or state[].is_stopping():
            return None
        var n: Int
        try:
            n = stream.read(buffer)
        except e:
            if e.kind() == .would_block:
                continue
            return None
        if n == 0:
            return None
        var scan_from = max(0, len(head) - 3)
        head.extend(Span(buffer)[:n])
        for i in range(scan_from, len(head) - 3):
            if (
                head[i] == 13
                and head[i + 1] == 10
                and head[i + 2] == 13
                and head[i + 3] == 10
            ):
                return String(from_utf8_lossy=Span(head)[:i])
    return None


def _header(lines: List[StringSpan[_]], name: StaticString) -> String:
    """Returns a request header, whose repeats are joined with commas."""
    var out = String()
    for i in range(1, len(lines)):
        var pair = lines[i].split(":", 1)
        if len(pair) == 2 and String(pair[0]).lower() == name:
            if out.byte_length() > 0:
                out.write(",")
            out.write(pair[1].strip())
    return out^


def _respond(
    stream: TCPStream,
    status: String,
    body: String,
    *,
    extra: String = "",
    head: Bool = False,
) raises:
    _respond_bytes(
        stream,
        status,
        List[Byte](body.as_bytes()),
        content_type="text/plain; charset=utf-8",
        extra=extra,
        head=head,
    )


def _respond_bytes(
    stream: TCPStream,
    status: String,
    body: List[Byte],
    *,
    content_type: StaticString,
    extra: String = "",
    head: Bool = False,
) raises:
    var response = String(
        "HTTP/1.1 ",
        status,
        "\r\nContent-Type: ",
        content_type,
        "\r\nContent-Length: ",
        len(body),
        "\r\n",
        extra,
        "Connection: close\r\n\r\n",
    )
    stream.write_all(response.as_bytes())
    if not head:
        stream.write_all(body)


struct MetricsServer(Movable):
    """Serves a registry at `/metrics` from a background thread.

    The server runs until `stop()` or the end of the process. Destroying the
    `MetricsServer` doesn't stop it, since Mojo destroys a value right after
    its last use, which would otherwise be the line that starts the server:

    ```mojo
    _ = MetricsServer(port=9100)
    run_app()
    ```

    It answers in the text, OpenMetrics or protobuf format, whichever the
    client's `Accept` header prefers.

    Call `stop()` at the end of a program that you start with `mojo run`. Mojo
    unloads the code there before the process exits, so a scrape at that very
    moment would crash it. A program from `mojo build` doesn't need that.

    A slow client doesn't hold up the others: each has its own thread, for up
    to 64 at once, and 5 seconds to send its request. The metrics are collected
    for one of them at a time. The server has no TLS or authentication, so bind it to an address that
    only your Prometheus can reach.
    """

    var _state: _StatePtr
    var _thread: Int
    var _port: UInt16
    var _host: Ipv4Addr

    def __init__(
        out self,
        *,
        port: UInt16,
        host: Ipv4Addr = Ipv4Addr.unspecified,
        registry: RegistryChoice = .default,
    ) raises IOError:
        """Binds the address and starts serving.

        Args:
            port: The port, or 0 to pick a free one, which `port()` returns.
            host: The address to bind, which defaults to every IPv4 interface.
            registry: The registry to serve. `.none` serves no metrics.

        Raises:
            If the address can't be bound or the thread can't start.
        """
        var listener = TCPListener(bind=.v4(SocketAddrV4(host, port)))
        self._host = host
        self._port = listener.local_addr().port()
        self._state = _StatePtr(_ServerState(listener^, registry.resolve()))
        var thread = 0
        # SAFETY: The thread owns this reference, and drops it when it returns.
        var for_thread = self._state
        var raw = (
            for_thread
            ^.unsafe_take_allocation().unsafe_leak().unsafe_bitcast[NoneType]()
        )
        var error = external_call["pthread_create", c_int](
            Pointer(to=thread), Int(0), _thread_main, raw
        )
        self._thread = thread
        if error != 0:
            # SAFETY: No thread started, so the reference is still unowned.
            _ = _StatePtr(
                unsafe_from_raw_pointer=raw.unsafe_bitcast[
                    _StatePtr._inner_type
                ]()
            )
            raise IOError(errno=ErrNo(Int(error)), operation="pthread_create")

    def port(self) -> UInt16:
        """Returns the port the server is bound to.

        Returns:
            The port number.
        """
        return self._port

    def wait(deinit self):
        """Blocks until the process exits."""
        _ = external_call["pthread_join", c_int](self._thread, Int(0))

    def stop(deinit self):
        """Stops the server, and waits for requests in progress to end."""
        self._state[].stop()
        # `accept()` has no portable way to be interrupted, so connect once to
        # wake it up.
        var host = self._host
        if host == Ipv4Addr.unspecified:
            host = Ipv4Addr.localhost
        try:
            _ = TCPStream(connect=.v4(SocketAddrV4(host, self._port)))
        except:
            pass
        _ = external_call["pthread_join", c_int](self._thread, Int(0))
        while self._state[].connection_count() > 0:
            sleep(0.001)

    def __deinit__(deinit self):
        """Leaves the server running."""
        _ = external_call["pthread_detach", c_int](self._thread)
