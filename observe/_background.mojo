"""Threads that work in the background until their owner is gone.

This uses POSIX threads:
https://pubs.opengroup.org/onlinepubs/9799919799/functions/pthread_create.html
"""

import libc
from std.atomic import Atomic
from std.ffi import ErrNo
from std.io import IOError
from std.memory import ArcPointer, OwnedPointer, Pointer
from std.time import perf_counter_ns, sleep

from .errors import OtlpError

comptime _longest_stop_ns = 1_000_000_000


struct Shared[State: Movable & Deinitable](Movable):
    """What a thread shares with its owner.

    Pass it on as an `ArcPointer`: an argument of this type would promise the
    compiler that no other thread changes it.
    """

    var state: Self.State
    var _is_stopping: UInt32
    """Whether the owner is gone. Only accessed atomically."""
    var _is_done: UInt32
    """Whether the thread is about to return. Only accessed atomically."""

    def __init__(out self, var state: Self.State):
        self.state = state^
        self._is_stopping = 0
        self._is_done = 0

    def is_stopping(self) -> Bool:
        return Atomic[UInt32].load(Pointer(to=self._is_stopping)) != 0


@fieldwise_init
struct _Start[State: Movable & Deinitable](Movable):
    """What a new thread gets: the function to call, and its argument."""

    var run: def(ArcPointer[Shared[Self.State]]) thin -> None
    var shared: ArcPointer[Shared[Self.State]]


struct BackgroundThread[State: Movable & Deinitable](Movable):
    """A thread that calls `run(shared)`. Destroying this asks `run` to return,
    and waits for that for up to a second.

    The thread can't just go on until the program exits: `mojo run` unloads
    the code when `main` returns, which would crash a thread that still runs
    it.
    """

    var _shared: ArcPointer[Shared[Self.State]]
    var _id: libc.pthread_t

    def __init__(
        out self,
        run: def(ArcPointer[Shared[Self.State]]) thin -> None,
        shared: ArcPointer[Shared[Self.State]],
    ) raises OtlpError:
        self._shared = shared
        self._id = 0
        # SAFETY: The thread owns this, and drops it when it returns.
        var raw = (
            OwnedPointer(_Start(run, shared))
            .unsafe_take_allocation()
            .unsafe_leak()
            .unsafe_bitcast[UInt8]()
        )
        var error = libc.pthread_create(
            Pointer(to=self._id), _main[Self.State], raw
        )
        if error != 0:
            # SAFETY: No thread started, so nothing else owns this.
            _ = OwnedPointer[_Start[Self.State]](
                unsafe_from_opaque_pointer=raw.unsafe_bitcast[NoneType]()
            )
            var reason = IOError(
                errno=ErrNo(Int(error)), operation="pthread_create"
            )
            raise OtlpError(.no_thread, String(reason))

    def __deinit__(deinit self):
        Atomic[UInt32].store(Pointer(to=self._shared[]._is_stopping), UInt32(1))
        var deadline = perf_counter_ns() + _longest_stop_ns
        while Atomic[UInt32].load(Pointer(to=self._shared[]._is_done)) == 0:
            if perf_counter_ns() > deadline:
                # The server doesn't answer. Leave the thread to it.
                _ = libc.pthread_detach(self._id)
                return
            sleep(0.001)
        _ = libc.pthread_join(self._id)


def _main[State: Movable & Deinitable](raw: libc.ThreadArg) -> libc.ThreadArg:
    """The thread's first function, which C calls."""
    # SAFETY: `BackgroundThread` leaked this for the thread to own.
    var start = OwnedPointer[_Start[State]](
        unsafe_from_opaque_pointer=raw.unsafe_bitcast[NoneType]()
    )
    var shared = start[].shared
    start[].run(shared)
    Atomic[UInt32].store(Pointer(to=shared[]._is_done), UInt32(1))
    # Nobody reads what the thread returns.
    return raw
