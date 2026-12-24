"""Sends finished spans and log records to a collector, from a background
thread."""

from std.experimental.sync import Mutex
from std.memory import ArcPointer
from std.time import perf_counter_ns, sleep

from ._background import BackgroundThread, Shared
from ._otlp import OtlpClient
from .errors import OtlpError
from .logs.logger import Logger

comptime _max_waiting = 8192
"""How many items can wait. More are dropped, so that a collector that's down
can't use up the memory."""
comptime _full_batch = 512
"""How many waiting items to send at once without waiting longer."""
comptime _max_batch = 2048
"""The most items in one request, since servers limit its size."""
comptime _longest_wait_ns = 1_000_000_000
comptime _max_attempts = 6
"""With pauses of 1, 2, 4, 8 and 16 seconds in between."""


struct _Queue(Movable):
    var items: List[String]
    """What to send, as JSON."""
    var in_flight: Int
    """How many items are being sent."""
    var dropped: Int
    var last_sent: Int
    """When a batch was last taken, on the monotonic clock."""
    var is_flushing: Bool

    def __init__(out self):
        self.items = []
        self.in_flight = 0
        self.dropped = 0
        self.last_sent = perf_counter_ns()
        self.is_flushing = False


struct _State(Movable):
    var client: OtlpClient
    var service: String
    var noun: String
    """What the items are, for the warnings."""
    var queue: Mutex[_Queue]

    def __init__(
        out self, var client: OtlpClient, service: String, noun: String
    ):
        self.client = client^
        self.service = service
        self.noun = noun
        self.queue = Mutex(_Queue())


comptime _StatePtr = ArcPointer[Shared[_State]]


struct Exporter(ImplicitlyCopyable):
    """A queue of items, which a thread empties until the last copy of this is
    gone."""

    var _shared: _StatePtr
    var _thread: ArcPointer[BackgroundThread[_State, _send_until_stopped]]

    def __init__(
        out self, var client: OtlpClient, *, service: String, noun: String
    ) raises OtlpError:
        self._shared = _StatePtr(Shared(_State(client^, service, noun)))
        self._thread = ArcPointer(
            BackgroundThread[_State, _send_until_stopped](self._shared)
        )

    def add(self, var item: String):
        """Queues an item, or drops it if too many are waiting."""
        var queue = self._shared[].state.queue.lock()
        if len(queue[].items) < _max_waiting:
            queue[].items.append(item^)
        else:
            queue[].dropped += 1

    def dropped(self) -> Int:
        """Returns how many items were lost."""
        var queue = self._shared[].state.queue.lock()
        return queue[].dropped

    def flush(self, timeout_seconds: Float64) -> Bool:
        """Waits until every item is sent, and returns whether that worked."""
        var before = self.dropped()
        var deadline = perf_counter_ns() + Int(timeout_seconds * 1e9)
        while True:
            var queue = self._shared[].state.queue.lock()
            if len(queue[].items) == 0 and queue[].in_flight == 0:
                return queue[].dropped == before
            queue[].is_flushing = True
            _ = queue^
            if perf_counter_ns() > deadline:
                return False
            sleep(0.005)


struct SendLog(Movable):
    """Warns on the standard error when sending starts to fail, and says when
    it works again. Losing data in silence would be hard to find out about."""

    var _log: Logger
    var _noun: String
    var _is_failing: Bool
    var _dropped: Int
    """How many lost items were reported."""

    def __init__(out self, service: String, noun: String):
        self._log = Logger(service, stream=.stderr)
        self._noun = noun
        self._is_failing = False
        self._dropped = 0

    def failed(mut self, error: String, *, will_retry: Bool):
        if not self._is_failing:
            self._is_failing = True
            self._log.warning(
                self._noun + " can't be sent",
                error=error,
                will_retry=will_retry,
            )

    def sent(mut self, error: String):
        """Reports a request that worked, except for what `error` says."""
        if error.byte_length() > 0:
            self.failed(error, will_retry=False)
        elif self._is_failing:
            self._is_failing = False
            self._log.info(self._noun + " are being sent again")

    def dropped(mut self, count: Int):
        """Reports items that were lost, given how many there were so far."""
        if count > self._dropped:
            self._log.warning(
                self._noun + " were dropped", dropped=count - self._dropped
            )
            self._dropped = count


def _send_until_stopped(shared: _StatePtr):
    var log = SendLog(shared[].state.service, shared[].state.noun)
    while True:
        # Check before taking the items, since more can come until then.
        var is_last = shared[].is_stopping()
        var items = _take(shared, is_last=is_last)
        if len(items) == 0:
            if is_last:
                return
            sleep(0.05)
            continue
        var is_sent = False
        for attempt in range(_max_attempts):
            var result = shared[].state.client.send(items)
            is_sent = result.is_sent
            if is_sent:
                log.sent(result.error)
                break
            log.failed(result.error, will_retry=result.can_retry)
            if not result.can_retry or attempt == _max_attempts - 1:
                break
            if not _pause(shared, 1 << attempt):
                break
        var dropped = _finish(shared, dropped=0 if is_sent else len(items))
        if is_sent:
            log.dropped(dropped)


def _pause(shared: _StatePtr, seconds: Int) -> Bool:
    """Waits, and returns whether to go on, which is false when the handles are
    gone."""
    for _ in range(seconds * 20):
        if shared[].is_stopping():
            return False
        sleep(0.05)
    return True


def _take(shared: _StatePtr, *, is_last: Bool) -> List[String]:
    """Returns the items to send now, if it's time to send any."""
    var queue = shared[].state.queue.lock()
    var now = perf_counter_ns()
    if len(queue[].items) == 0:
        queue[].last_sent = now
        queue[].is_flushing = False
        return []
    if (
        len(queue[].items) < _full_batch
        and now - queue[].last_sent < _longest_wait_ns
        and not queue[].is_flushing
        and not is_last
    ):
        return []
    var out = List[String]()
    swap(out, queue[].items)
    if len(out) > _max_batch:
        for i in range(_max_batch, len(out)):
            queue[].items.append(out[i])
        out.shrink(_max_batch)
    else:
        queue[].is_flushing = False
    queue[].in_flight = len(out)
    queue[].last_sent = now
    return out^


def _finish(shared: _StatePtr, *, dropped: Int) -> Int:
    """Ends a batch, and returns how many items were lost so far."""
    var queue = shared[].state.queue.lock()
    queue[].in_flight = 0
    queue[].dropped += dropped
    return queue[].dropped
