"""Sends finished spans to a collector, from a background thread."""

from std.atomic import Atomic
from std.experimental.sync import Mutex
from std.ffi import ErrNo, c_int, external_call
from std.io import IOError
from std.memory import ArcPointer, Pointer
from std.time import perf_counter_ns, sleep

from .._http import HttpEndpoint
from .._json import json_string
from ..logs.logger import Logger
from .errors import TraceError

comptime _max_waiting = 8192
"""How many spans can wait. More are dropped, so that a collector that's down
can't use up the memory."""
comptime _full_batch = 512
"""How many waiting spans to send at once without waiting longer."""
comptime _longest_wait_ns = 1_000_000_000
comptime _longest_stop_ns = 1_000_000_000
comptime _max_attempts = 6
"""With pauses of 1, 2, 4, 8 and 16 seconds in between."""


struct _Queue(Movable):
    var spans: List[String]
    """Finished spans, as JSON."""
    var in_flight: Int
    """How many spans are being sent."""
    var dropped: Int
    var last_sent: Int
    """When a batch was last taken, on the monotonic clock."""
    var is_flushing: Bool

    def __init__(out self):
        self.spans = []
        self.in_flight = 0
        self.dropped = 0
        self.last_sent = perf_counter_ns()
        self.is_flushing = False


struct _ExporterState(Movable):
    """What the thread shares with the handles. A method with `mut self` here
    would promise the compiler that no other thread changes it."""

    var endpoint: HttpEndpoint
    var service: String
    var queue: Mutex[_Queue]
    var is_stopping: UInt32
    """Whether the handles are gone. Only accessed atomically."""
    var is_done: UInt32
    """Whether the thread is about to return. Only accessed atomically."""

    def __init__(out self, var endpoint: HttpEndpoint, service: String):
        self.endpoint = endpoint^
        self.service = service
        self.queue = Mutex(_Queue())
        self.is_stopping = 0
        self.is_done = 0


comptime _StatePtr = ArcPointer[_ExporterState]


def _is_stopping(state: _StatePtr) -> Bool:
    return Atomic[UInt32].load(Pointer(to=state[].is_stopping)) != 0


struct _Thread(Movable):
    """The thread that sends the spans. Destroying this ends it, after it has
    tried once more to send what's left.

    It can't just go on until the program exits: `mojo run` unloads the code
    when `main` returns, which would crash a thread that still runs it.
    """

    var state: _StatePtr
    var id: Int

    def __init__(out self, state: _StatePtr) raises TraceError:
        self.state = state
        # SAFETY: The thread owns this reference, and drops it when it returns.
        var for_thread = state
        var raw = (
            for_thread
            ^.unsafe_take_allocation().unsafe_leak().unsafe_bitcast[NoneType]()
        )
        self.id = 0
        var error = external_call["pthread_create", c_int](
            Pointer(to=self.id), Int(0), _thread_main, raw
        )
        if error != 0:
            # SAFETY: No thread started, so the reference is still unowned.
            _ = _StatePtr(
                unsafe_from_raw_pointer=raw.unsafe_bitcast[
                    _StatePtr._inner_type
                ]()
            )
            var reason = IOError(
                errno=ErrNo(Int(error)), operation="pthread_create"
            )
            raise TraceError(.no_thread, String(reason))

    def __deinit__(deinit self):
        Atomic[UInt32].store(Pointer(to=self.state[].is_stopping), UInt32(1))
        var deadline = perf_counter_ns() + _longest_stop_ns
        while Atomic[UInt32].load(Pointer(to=self.state[].is_done)) == 0:
            if perf_counter_ns() > deadline:
                # The collector doesn't answer. Leave the thread to it.
                _ = external_call["pthread_detach", c_int](self.id)
                return
            sleep(0.001)
        _ = external_call["pthread_join", c_int](self.id, Int(0))


struct Exporter(ImplicitlyCopyable):
    """A queue of finished spans, which a thread empties until the last copy of
    this is gone."""

    var _state: _StatePtr
    var _thread: ArcPointer[_Thread]

    def __init__(
        out self, var endpoint: HttpEndpoint, service: String
    ) raises TraceError:
        self._state = _StatePtr(_ExporterState(endpoint^, service))
        self._thread = ArcPointer(_Thread(self._state))

    def add(self, var span: String):
        """Queues a span, or drops it if too many are waiting."""
        var queue = self._state[].queue.lock()
        if len(queue[].spans) < _max_waiting:
            queue[].spans.append(span^)
        else:
            queue[].dropped += 1

    def dropped(self) -> Int:
        """Returns how many spans were lost."""
        var queue = self._state[].queue.lock()
        return queue[].dropped

    def flush(self, timeout_seconds: Float64) -> Bool:
        """Waits until every span is sent, and returns whether that worked."""
        var before = self.dropped()
        var deadline = perf_counter_ns() + Int(timeout_seconds * 1e9)
        while True:
            var queue = self._state[].queue.lock()
            if len(queue[].spans) == 0 and queue[].in_flight == 0:
                return queue[].dropped == before
            queue[].is_flushing = True
            _ = queue^
            if perf_counter_ns() > deadline:
                return False
            sleep(0.005)


@fieldwise_init
struct _Result(Copyable):
    var is_sent: Bool
    var can_retry: Bool
    var error: String


comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]


def _thread_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `_Thread` leaked this reference for the thread to own.
    var state = _StatePtr(
        unsafe_from_raw_pointer=raw.unsafe_bitcast[_StatePtr._inner_type]()
    )
    _send_until_stopped(state)
    Atomic[UInt32].store(Pointer(to=state[].is_done), UInt32(1))
    return None


def _send_until_stopped(state: _StatePtr):
    # Losing traces in silence would be hard to find out about.
    var log = Logger(state[].service, stream=.stderr)
    var is_failing = False
    while True:
        # Check before taking the spans, since more can come until then.
        var is_last = _is_stopping(state)
        var spans = _take(state, is_last=is_last)
        if len(spans) == 0:
            if is_last:
                return
            sleep(0.05)
            continue
        var is_sent = False
        for attempt in range(_max_attempts):
            var result = _send(state, spans)
            is_sent = result.is_sent
            if is_sent:
                break
            if not is_failing:
                is_failing = True
                log.warning(
                    "traces can't be sent",
                    error=result.error,
                    will_retry=result.can_retry,
                )
            if not result.can_retry or attempt == _max_attempts - 1:
                break
            if not _pause(state, 1 << attempt):
                break
        _finish(state, dropped=0 if is_sent else len(spans))
        if is_sent and is_failing:
            is_failing = False
            log.info("traces are being sent again")


def _pause(state: _StatePtr, seconds: Int) -> Bool:
    """Waits, and returns whether to go on, which is false when the handles are
    gone."""
    for _ in range(seconds * 20):
        if _is_stopping(state):
            return False
        sleep(0.05)
    return True


def _take(state: _StatePtr, *, is_last: Bool) -> List[String]:
    """Returns the spans to send now, if it's time to send any."""
    var queue = state[].queue.lock()
    var now = perf_counter_ns()
    if len(queue[].spans) == 0:
        queue[].last_sent = now
        queue[].is_flushing = False
        return []
    if (
        len(queue[].spans) < _full_batch
        and now - queue[].last_sent < _longest_wait_ns
        and not queue[].is_flushing
        and not is_last
    ):
        return []
    var out = List[String]()
    swap(out, queue[].spans)
    queue[].in_flight = len(out)
    queue[].last_sent = now
    queue[].is_flushing = False
    return out^


def _finish(state: _StatePtr, *, dropped: Int):
    var queue = state[].queue.lock()
    queue[].in_flight = 0
    queue[].dropped += dropped


def _send(state: _StatePtr, spans: List[String]) -> _Result:
    """Sends a batch once."""
    var body = String(
        '{"resourceSpans":[{"resource":{"attributes":[',
        '{"key":"service.name","value":{"stringValue":',
        json_string(state[].service),
        '}},{"key":"telemetry.sdk.language","value":{"stringValue":',
        '"mojo"}},{"key":"telemetry.sdk.name","value":{"stringValue":',
        '"observe"}}]},"scopeSpans":[{"scope":{"name":"observe"},"spans":[',
    )
    for i in range(len(spans)):
        if i > 0:
            body.write(",")
        body.write(spans[i])
    body.write("]}]}]}")
    try:
        var response = state[].endpoint.send(
            "POST",
            "/v1/traces",
            body.as_bytes(),
            content_type="application/json",
        )
        match response.status:
            case 200 | 202:
                return _Result(True, False, "")
            case 408 | 429 | 502 | 503 | 504:
                return _Result(False, True, String(response.status))
            case _:
                return _Result(
                    False,
                    False,
                    String(t"{response.status} {response.body}"),
                )
    except error:
        return _Result(False, True, String(error))
