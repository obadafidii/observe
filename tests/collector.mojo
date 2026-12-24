"""A pretend collector, for the tests of what gets sent."""

from std.experimental.net.blocking import TCPListener
from std.net import Ipv4Addr, SocketAddrV4
from std.testing import assert_true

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


def after(text: String, name: String) raises -> String:
    """Returns the string value of the first JSON field called `name`."""
    var key = String(t'"{name}":"')
    guard case .some(start) = text.find(key) else:
        raise Error("no ", name, " in ", text)
    var rest = text[byte = start + key.byte_length() :]
    return String(rest.split('"')[0])
