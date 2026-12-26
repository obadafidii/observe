"""`observe` has to compile beside libraries that call the C socket functions
themselves, such as flare. Mojo rejects a program that declares one C function
in two ways, so this file declares `accept` the way that they do.
"""

from std.ffi import c_int, c_uint, external_call
from std.memory import Pointer
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal

from observe import MetricsServer


def _accept_like_flare(fd: c_int) -> c_int:
    var address = Array[Byte, 128](fill=0)
    var length = c_uint(128)
    var pointer = Pointer(to=address).unsafe_bitcast[NoneType]()
    comptime if CompilationTarget.is_linux():
        return external_call["accept4", c_int](
            fd, pointer, Pointer(to=length), c_int(0)
        )
    else:
        return external_call["accept", c_int](fd, pointer, Pointer(to=length))


def test_compiles_beside_another_accept() raises:
    var server = MetricsServer(port=0, host=.localhost, registry=.none)
    assert_equal(_accept_like_flare(-1), -1)
    server^.stop()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
