"""`observe` has to compile beside libraries that call the same C functions.
Mojo rejects a program that declares one C function in two ways, so this file
calls them through `libc`, whose declarations flare and the standard library
match.
"""

import libc
from std.memory import Pointer
from std.testing import TestSuite, assert_equal, assert_true

from observe import MetricsServer
from observe._net import resolve


def test_look_up_beside_libc() raises:
    assert_true(len(resolve("localhost", 80)) > 0)

    var hints = Array[Int32, 12](fill=0)
    var first = Optional[MutPointer[UInt8, MutUntrackedOrigin]](None)
    var name = String("localhost")
    assert_equal(
        libc.getaddrinfo(
            name.as_c_string_span(), Pointer(to=hints), Pointer(to=first)
        ),
        0,
    )
    libc.freeaddrinfo(first.value())


def _return_argument(argument: libc.ThreadArg) -> libc.ThreadArg:
    return argument


def test_threads_beside_libc() raises:
    var server = MetricsServer(port=0, host=.localhost, registry=.none)
    var value: UInt8 = 0
    var thread: libc.pthread_t = 0
    var argument = Pointer(to=value).unsafe_origin_cast[MutUntrackedOrigin]()
    assert_equal(
        libc.pthread_create(Pointer(to=thread), _return_argument, argument), 0
    )
    assert_equal(libc.pthread_join(thread), 0)
    server^.stop()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
