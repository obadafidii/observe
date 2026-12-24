"""Bindings to the few libc functions this library needs."""

from std.ffi import c_int, c_ssize_t, external_call
from std.memory import Pointer
from std.os import abort
from std.sys import CompilationTarget
from std.sys._libc_errno import ErrNo, get_errno


def unix_clock() -> Tuple[Int, Int]:
    """Returns the current Unix time in seconds, and the nanoseconds past it."""
    # struct timespec: two 64-bit fields on 64-bit Linux and macOS.
    var ts: Array[Int64, 2] = [0, 0]
    _ = external_call["clock_gettime", c_int](c_int(0), Pointer(to=ts))
    return Int(ts[0]), Int(ts[1])


def unix_time() -> Float64:
    """Returns the current Unix time in seconds."""
    var seconds, nanos = unix_clock()
    return Float64(seconds) + Float64(nanos) / 1e9


def random_words[count: Int]() -> Array[UInt64, count]:
    """Returns random numbers from the system, which differ in every process.

    `std.random` starts from the same seed each time unless it's told not to.
    """
    comptime assert count * 8 <= 256, "getentropy gives at most 256 bytes"
    var words = Array[UInt64, count](fill=0)
    # SAFETY: `words` has room for the `count * 8` bytes that this writes.
    if external_call["getentropy", c_int](Pointer(to=words), count * 8) != 0:
        abort("observe: the system has no random numbers")
    return words^


def write_fully(fd: c_int, bytes: Span[Byte, _]) -> Bool:
    """Writes all of `bytes`, and returns whether that worked."""
    var done = 0
    while done < len(bytes):
        var rest = bytes[done : len(bytes)]
        # SAFETY: `bytes` is borrowed, so it stays valid for the call.
        var written = external_call["write", c_ssize_t](
            fd, rest.unsafe_ptr(), len(rest)
        )
        if written > 0:
            done += Int(written)
        elif written == 0 or get_errno() != ErrNo.EINTR:
            return False
    return True


def cpu_seconds() -> Optional[Float64]:
    """Returns the user and system CPU time this process has used."""
    # struct rusage is 144 bytes, and starts with two `timeval`s. The
    # microseconds are 32 bits on macOS and 64 on Linux, but always fit in the
    # low 32 of a little-endian word.
    var usage = Array[Int64, 32](fill=0)
    if external_call["getrusage", c_int](c_int(0), Pointer(to=usage)) != 0:
        return None
    var micros = (usage[1] & 0xFFFFFFFF) + (usage[3] & 0xFFFFFFFF)
    return Float64(usage[0] + usage[2]) + Float64(micros) / 1e6


def max_open_files() -> Optional[Float64]:
    """Returns the soft limit on open file descriptors, if there is one."""
    var limit: Array[UInt64, 2] = [0, 0]
    var resource: c_int  # RLIMIT_NOFILE
    comptime if CompilationTarget.is_linux():
        resource = 7
    elif CompilationTarget.is_macos():
        resource = 8
    else:
        CompilationTarget.unsupported_target_error[operation="getrlimit"]()
    if external_call["getrlimit", c_int](resource, Pointer(to=limit)) != 0:
        return None
    if limit[0] >= UInt64(1) << 62:  # RLIM_INFINITY
        return None
    return Float64(limit[0])


def _macos_process_info(flavor: Int, buffer: MutSpan[UInt64, _]) -> Int:
    """Fills `buffer` with what the system knows about this process, and
    returns how many bytes it wrote."""
    comptime if not CompilationTarget.is_macos():
        CompilationTarget.unsupported_target_error[operation="proc_pidinfo"]()
    # SAFETY: The size is that of `buffer`, which is borrowed for the call.
    return Int(
        external_call["proc_pidinfo", c_int](
            external_call["getpid", c_int](),
            c_int(flavor),
            UInt64(0),
            buffer.unsafe_ptr(),
            c_int(len(buffer) * 8),
        )
    )


def macos_memory() -> Optional[Tuple[Float64, Float64]]:
    """Returns the virtual and the resident memory size in bytes."""
    # struct proc_taskinfo is 96 bytes, and starts with these two.
    var info = List[UInt64](length=12, fill=0)
    if _macos_process_info(4, info) != 96:  # PROC_PIDTASKINFO
        return None
    return Float64(info[0]), Float64(info[1])


def macos_start_time() -> Optional[Float64]:
    """Returns the Unix time when this process started, in seconds."""
    # struct proc_bsdinfo is 136 bytes, and ends with the seconds and
    # microseconds.
    var info = List[UInt64](length=17, fill=0)
    if _macos_process_info(3, info) != 136:  # PROC_PIDTBSDINFO
        return None
    return Float64(info[15]) + Float64(info[16]) / 1e6


def macos_open_files() -> Optional[Float64]:
    """Returns the number of open file descriptors."""
    # struct proc_fdinfo is 8 bytes. The list is cut off at the size of the
    # buffer, so a full one may be missing some.
    var size = 1024
    while size <= 1 << 20:
        var files = List[UInt64](length=size, fill=0)
        var written = _macos_process_info(1, files)  # PROC_PIDLISTFDS
        if written <= 0:
            return None
        if written < size * 8:
            return Float64(written // 8)
        size *= 4
    return None


def linux_sysconf(name: Int) -> Int:
    return external_call["sysconf", Int](c_int(name))
