"""Threads that work in the background until their owner is gone."""

from std.atomic import Atomic
from std.ffi import ErrNo, c_int, external_call
from std.io import IOError
from std.memory import ArcPointer, Pointer
from std.time import perf_counter_ns, sleep

from .errors import OtlpError

comptime _longest_stop_ns = 1_000_000_000
comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]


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


struct BackgroundThread[
    State: Movable & Deinitable,
    run: def(ArcPointer[Shared[State]]) thin -> None,
](Movable):
    """A thread that calls `run`. Destroying this asks `run` to return, and
    waits for that for up to a second.

    The thread can't just go on until the program exits: `mojo run` unloads
    the code when `main` returns, which would crash a thread that still runs
    it.
    """

    comptime _StatePtr = ArcPointer[Shared[Self.State]]

    var _shared: Self._StatePtr
    var _id: Int

    def __init__(
        out self, shared: ArcPointer[Shared[Self.State]]
    ) raises OtlpError:
        self._shared = shared
        # SAFETY: The thread owns this reference, and drops it when it returns.
        var for_thread = shared
        var raw = (
            for_thread
            ^.unsafe_take_allocation().unsafe_leak().unsafe_bitcast[NoneType]()
        )
        self._id = 0
        var error = external_call["pthread_create", c_int](
            Pointer(to=self._id), Int(0), _main[Self.State, Self.run], raw
        )
        if error != 0:
            # SAFETY: No thread started, so the reference is still unowned.
            _ = Self._StatePtr(
                unsafe_from_raw_pointer=raw.unsafe_bitcast[
                    Self._StatePtr._inner_type
                ]()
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
                _ = external_call["pthread_detach", c_int](self._id)
                return
            sleep(0.001)
        _ = external_call["pthread_join", c_int](self._id, Int(0))


def _main[
    State: Movable & Deinitable,
    run: def(ArcPointer[Shared[State]]) thin -> None,
](raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `BackgroundThread` leaked this reference for the thread to own.
    var shared = ArcPointer[Shared[State]](
        unsafe_from_raw_pointer=raw.unsafe_bitcast[
            ArcPointer[Shared[State]]._inner_type
        ]()
    )
    run(shared)
    Atomic[UInt32].store(Pointer(to=shared[]._is_done), UInt32(1))
    return None
