"""Socket timeouts and host name lookup, which `std.net` doesn't have yet, and
an `accept()` that works beside other network libraries."""

import libc
from std.experimental.net.blocking import TCPListener, TCPStream
from std.ffi import OwnedDLHandle, c_int
from std.io import FileDescriptor, IOError, RawFileDescriptor
from std.memory import Pointer
from std.net import Ipv4Addr, Ipv6Addr, SocketAddr
from std.net._socket import Socket as _Socket
from std.net.option import SettableSocketOption
from std.sys import CompilationTarget


struct _Timeout[linux: c_int, macos: c_int](SettableSocketOption):
    """`SO_RCVTIMEO` or `SO_SNDTIMEO`, in whole seconds."""

    comptime OptionType = Int

    @staticmethod
    def set_option(socket: _Socket, var option: Int) raises IOError:
        # struct timeval is 16 bytes on both systems.
        var timeval: Array[Int64, 2] = [Int64(option), 0]
        var level: c_int
        var name: c_int
        comptime if CompilationTarget.is_linux():
            level = 1  # SOL_SOCKET
            name = Self.linux
        elif CompilationTarget.is_macos():
            level = 0xFFFF  # SOL_SOCKET
            name = Self.macos
        else:
            CompilationTarget.unsupported_target_error[operation="timeouts"]()
        # SAFETY: `socket` stays open for the call, because it's borrowed.
        var status = libc.setsockopt(
            socket.unsafe_fd(), level, name, Pointer(to=timeval), 16
        )
        if status != 0:
            raise IOError.last_os_error("setsockopt")


comptime ReceiveTimeout = _Timeout[20, 0x1006]
comptime SendTimeout = _Timeout[21, 0x1005]


struct ConnectTimeout(SettableSocketOption):
    """How long `connect()` waits, in whole seconds. By default, that's more
    than a minute."""

    comptime OptionType = Int

    @staticmethod
    def set_option(socket: _Socket, var option: Int) raises IOError:
        comptime if CompilationTarget.is_macos():
            # `TCP_CONNECTIONTIMEOUT` of `IPPROTO_TCP`:
            # https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/tcp.h
            socket.set_option(level=6, name=0x20, value=c_int(option))
        else:
            # `SO_SNDTIMEO` is for `connect()` too:
            # https://man7.org/linux/man-pages/man7/socket.7.html
            SendTimeout.set_option(socket, option)


def accept(listener: TCPListener) raises -> TCPStream:
    """Waits for a client.

    `TCPListener.accept()` does the same, but no program can use it together
    with a library that declares the C function in another way, as flare does:
    Mojo then refuses to compile it. Looking the function up while the program
    runs declares nothing.
    """
    var process = OwnedDLHandle()
    var fd = listener._socket.unsafe_fd()
    var client: c_int
    # Null pointers, since nobody needs the client's address. Programs that
    # this one starts mustn't inherit the socket, hence the flags.
    comptime if CompilationTarget.is_linux():
        comptime close_on_exec = c_int(0x80000)  # SOCK_CLOEXEC
        client = process.get_function[c_int]("accept4")(
            fd, Int(0), Int(0), close_on_exec
        )
    elif CompilationTarget.is_macos():
        client = process.get_function[c_int]("accept")(fd, Int(0), Int(0))
        if client >= 0:
            comptime set_close_on_exec = 0x20006601  # FIOCLEX
            _ = process.get_function[c_int]("ioctl")(client, set_close_on_exec)
    else:
        CompilationTarget.unsupported_target_error[operation="accept"]()
    if client < 0:
        raise IOError.last_os_error("accept")
    # SAFETY: The descriptor is new, so nothing else closes it.
    var owned = FileDescriptor(unsafe_raw_fd=RawFileDescriptor(client))
    return TCPStream(_Socket(owned^))


def _read[T: ImplicitlyCopyable](address: Int) -> T:
    """Reads a field of a C struct. `address` must hold a valid `T`."""
    # SAFETY: The caller promises that `address` holds a valid `T`.
    return Pointer[T, ImmUntrackedOrigin](unsafe_from_address=address)[]


def _read_octets[size: Int](address: Int) -> Array[Byte, size]:
    var octets = Array[Byte, size](fill=0)
    comptime for i in range(size):
        octets[i] = _read[Byte](address + i)
    return octets^


# The parts of `struct addrinfo` and `sockaddr` that differ between systems.
def _address_offset() -> Int:
    # `ai_addr` comes after the canonical name on macOS and before it on Linux.
    comptime if CompilationTarget.is_linux():
        return 24
    elif CompilationTarget.is_macos():
        return 32
    else:
        CompilationTarget.unsupported_target_error[operation="getaddrinfo"]()


def _af_inet6() -> Int32:
    comptime if CompilationTarget.is_linux():
        return 10
    elif CompilationTarget.is_macos():
        return 30
    else:
        CompilationTarget.unsupported_target_error[operation="getaddrinfo"]()


def resolve(var host: String, port: UInt16) -> List[SocketAddr]:
    """Returns the addresses of a host name or a literal IP address, in the
    order the system prefers them, or none if it can't be found."""
    # struct addrinfo is 48 bytes on both systems: the int fields flags,
    # family, socktype and protocol, then a length and three pointers.
    var hints = Array[Int32, 12](fill=0)
    hints[2] = 1  # SOCK_STREAM
    var first = 0
    var out = List[SocketAddr]()
    var error = libc.getaddrinfo(
        host.as_c_string_span(), Pointer(to=hints), Pointer(to=first)
    )
    if error != 0:
        return out^

    # `getaddrinfo` returned a linked list that stays valid until
    # `freeaddrinfo`, and each `ai_addr` points to a `sockaddr` of the size
    # that its family implies. That's what makes these reads valid.
    var entry = first
    while entry != 0:
        var family = _read[Int32](entry + 4)
        var address = _read[Int](entry + _address_offset())
        if family == 2:  # AF_INET
            var ip = Ipv4Addr(octets=_read_octets[4](address + 4))
            out.append(SocketAddr(.v4(ip), port))
        elif family == _af_inet6():
            var ip = Ipv6Addr(octets=_read_octets[16](address + 8))
            out.append(SocketAddr(.v6(ip), port))
        entry = _read[Int](entry + 40)
    libc.freeaddrinfo(
        MutPointer[UInt8, MutUntrackedOrigin](unsafe_from_address=first)
    )
    return out^
