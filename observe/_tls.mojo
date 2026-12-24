"""TLS for the HTTP client, from the system's or Pixi's OpenSSL 3.

OpenSSL is loaded when the first `https` request is sent, so programs without
one don't need it.
"""

from std.experimental.net.blocking import TCPStream
from std.ffi import OwnedDLHandle, c_int
from std.memory import Pointer
from std.os import getenv
from std.sys import CompilationTarget

# From OpenSSL's headers. They're part of its stable interface.
comptime _ssl_error_want_read = 2
comptime _ssl_error_zero_return = 6
comptime _set_min_version = c_int(123)
comptime _set_host_name = c_int(55)
comptime _tls_1_2 = 0x0303
comptime _verify_peer = c_int(1)

comptime _null = 0


def _open_library() raises -> OwnedDLHandle:
    """Loads OpenSSL, from Pixi's environment if there is one."""
    var name: String
    # Not unloading the library when the handle closes keeps what OpenSSL
    # registers for the program's exit valid.
    var flags: Int  # RTLD_NOW | RTLD_NODELETE
    comptime if CompilationTarget.is_linux():
        name = "libssl.so.3"
        flags = 0x1002
    elif CompilationTarget.is_macos():
        name = "libssl.3.dylib"
        flags = 0x82
    else:
        CompilationTarget.unsupported_target_error[operation="TLS"]()
    var paths = List[String]()
    var environment = getenv("CONDA_PREFIX")
    if environment.byte_length() > 0:
        paths.append(String(environment, "/lib/", name))
    paths.append(name)
    comptime if CompilationTarget.is_macos():
        paths.append("/opt/homebrew/opt/openssl@3/lib/" + name)
    for path in paths:
        try:
            return OwnedDLHandle(path, flags)
        except:
            pass
    raise Error("https needs OpenSSL 3, and ", name, " can't be found")


trait Stream(Deinitable, Movable):
    """A connection to a server."""

    def write_all(self, bytes: Span[Byte, _]) raises:
        ...

    def read(self, buffer: MutSpan[Byte, _]) raises -> Int:
        ...


struct TlsStream(Stream):
    """An encrypted connection to a server whose certificate was checked.

    OpenSSL reads and writes memory here, never the socket. That keeps the
    socket's timeouts, and its protection from `SIGPIPE`.
    """

    var _stream: TCPStream
    var _library: OwnedDLHandle
    var _context: Int
    var _ssl: Int
    var _incoming: Int
    """What the socket received, for OpenSSL to decrypt. `_ssl` owns it."""
    var _outgoing: Int
    """What OpenSSL encrypted, for the socket to send. `_ssl` owns it."""

    def __init__(out self, var stream: TCPStream, var host: String) raises:
        """Starts TLS on a new connection.

        Raises:
            If OpenSSL can't be found, or the server's certificate isn't valid
            for `host`.
        """
        self._stream = stream^
        self._library = _open_library()
        self._context = 0
        self._ssl = 0
        self._incoming = 0
        self._outgoing = 0

        # SAFETY: The arguments match the C functions' declarations. Pointers
        # that OpenSSL returns are kept as `Int`, checked, and freed once in
        # `__deinit__`.
        ref c = self._library
        self._context = c.get_function[Int]("SSL_CTX_new")(
            c.get_function[Int]("TLS_client_method")()
        )
        if self._context == 0:
            raise Error("OpenSSL can't start")
        _ = c.get_function[Int]("SSL_CTX_ctrl")(
            self._context, _set_min_version, _tls_1_2, _null
        )
        # These honor `SSL_CERT_FILE` and `SSL_CERT_DIR`.
        _ = c.get_function[c_int]("SSL_CTX_set_default_verify_paths")(
            self._context
        )
        _ = c.get_function[NoneType]("SSL_CTX_set_verify")(
            self._context, _verify_peer, _null
        )
        self._ssl = c.get_function[Int]("SSL_new")(self._context)
        if self._ssl == 0:
            raise Error("OpenSSL can't start")

        var memory = c.get_function[Int]("BIO_s_mem")()
        self._incoming = c.get_function[Int]("BIO_new")(memory)
        self._outgoing = c.get_function[Int]("BIO_new")(memory)
        _ = c.get_function[NoneType]("SSL_set_bio")(
            self._ssl, self._incoming, self._outgoing
        )

        # The certificate has to be for this address or this name.
        var name = host.as_c_string_span()
        var is_address = c.get_function[c_int]("X509_VERIFY_PARAM_set1_ip_asc")(
            c.get_function[Int]("SSL_get0_param")(self._ssl), name
        )
        if is_address != 1:
            _ = c.get_function[Int]("SSL_ctrl")(
                self._ssl, _set_host_name, 0, name
            )
            if c.get_function[c_int]("SSL_set1_host")(self._ssl, name) != 1:
                raise Error("invalid host name")
        _ = c.get_function[NoneType]("SSL_set_connect_state")(self._ssl)
        self._handshake()

    def __deinit__(deinit self):
        try:
            # SAFETY: Nothing else frees these, and freeing null does nothing.
            _ = self._library.get_function[NoneType]("SSL_free")(self._ssl)
            _ = self._library.get_function[NoneType]("SSL_CTX_free")(
                self._context
            )
        except:
            pass

    def _handshake(self) raises:
        while True:
            self._clear_errors()
            var status = self._library.get_function[c_int]("SSL_do_handshake")(
                self._ssl
            )
            # On failure too: it may be the reason, for the server's log.
            self._send_outgoing()
            if status == 1:
                return
            if self._error(status) != _ssl_error_want_read:
                raise Error("TLS failed: ", self._reason())
            if not self._receive_incoming():
                raise Error("TLS failed: the server closed the connection")

    def write_all(self, bytes: Span[Byte, _]) raises:
        """Sends bytes."""
        var done = 0
        while done < len(bytes):
            var chunk = bytes[done : min(done + 16384, len(bytes))]
            self._clear_errors()
            # SAFETY: `bytes` is borrowed, so it stays valid for the call.
            var written = self._library.get_function[c_int]("SSL_write")(
                self._ssl, chunk.unsafe_ptr(), c_int(len(chunk))
            )
            if written <= 0:
                raise Error("TLS failed: ", self._reason())
            done += Int(written)
            self._send_outgoing()

    def read(self, buffer: MutSpan[Byte, _]) raises -> Int:
        """Receives bytes, and returns how many: 0 at the end."""
        while True:
            self._clear_errors()
            # SAFETY: `buffer` is borrowed, so it stays valid for the call.
            var count = self._library.get_function[c_int]("SSL_read")(
                self._ssl, buffer.unsafe_ptr(), c_int(len(buffer))
            )
            if count > 0:
                return Int(count)
            var error = self._error(count)
            if error == _ssl_error_zero_return:
                return 0
            if error != _ssl_error_want_read:
                raise Error("TLS failed: ", self._reason())
            self._send_outgoing()
            if not self._receive_incoming():
                return 0

    def _send_outgoing(self) raises:
        var buffer = List[Byte](length=16384, fill=0)
        while True:
            # SAFETY: The size is that of `buffer`.
            var count = self._library.get_function[c_int]("BIO_read")(
                self._outgoing, buffer.unsafe_ptr(), c_int(len(buffer))
            )
            if count <= 0:
                return
            self._stream.write_all(Span(buffer)[: Int(count)])

    def _receive_incoming(self) raises -> Bool:
        """Waits for bytes from the server, and returns whether any came."""
        var buffer = List[Byte](length=16384, fill=0)
        var count = self._stream.read(buffer)
        if count == 0:
            return False
        # SAFETY: `read` filled `count` bytes of `buffer`.
        var written = self._library.get_function[c_int]("BIO_write")(
            self._incoming, buffer.unsafe_ptr(), c_int(count)
        )
        if Int(written) != count:
            raise Error("TLS failed: out of memory")
        return True

    def _clear_errors(self) raises:
        # `SSL_get_error` also looks at errors that earlier calls left.
        _ = self._library.get_function[NoneType]("ERR_clear_error")()

    def _error(self, status: c_int) raises -> Int:
        return Int(
            self._library.get_function[c_int]("SSL_get_error")(
                self._ssl, status
            )
        )

    def _reason(self) raises -> String:
        ref c = self._library
        var verdict = c.get_function[Int]("SSL_get_verify_result")(self._ssl)
        var text: Int
        if verdict != 0:
            text = c.get_function[Int]("X509_verify_cert_error_string")(verdict)
        else:
            text = c.get_function[Int]("ERR_reason_error_string")(
                c.get_function[UInt64]("ERR_get_error")()
            )
        if text == 0:
            return "unknown reason"
        # SAFETY: Both functions return static, null-terminated strings.
        return String(
            unsafe_from_utf8_ptr=Pointer[Byte, ImmUntrackedOrigin](
                unsafe_from_address=text
            )
        )
