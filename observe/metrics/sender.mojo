"""Sends metrics to an OpenTelemetry collector."""

from std.experimental.sync import Mutex
from std.math import isfinite
from std.memory import ArcPointer
from std.time import perf_counter_ns, sleep

from .._background import BackgroundThread, Shared
from .._exporter import SendLog
from .._otlp import OtlpClient, SendResult
from .._sys import unix_time
from ..errors import OtlpError
from ._otlp import metric_to_otlp
from .registry import Registry, RegistryChoice

comptime _max_request_bytes = 4 * 1024 * 1024
"""When to start another request, since servers limit the size of one."""


struct _State(Movable):
    var client: OtlpClient
    var service: String
    var registry: Registry
    var interval_ns: Int
    var log: Mutex[SendLog]
    """Held while sending, so that an older state never arrives after a newer
    one."""

    def __init__(
        out self,
        var client: OtlpClient,
        service: String,
        var registry: Registry,
        interval_ns: Int,
    ):
        self.client = client^
        self.service = service
        self.registry = registry^
        self.interval_ns = interval_ns
        self.log = Mutex(SendLog(service, "metrics"))


comptime _StatePtr = ArcPointer[Shared[_State]]


struct MetricsSender(ImplicitlyCopyable):
    """Sends a registry's metrics to an OpenTelemetry collector or to
    Prometheus, for services that Prometheus can't scrape.

    ```mojo
    with MetricsSender("checkout"):
        serve()
    ```

    A thread sends every metric each `interval`, as OTLP over HTTP, so your
    code never waits for it. The first time is after a second. If the server
    can't be reached, nothing is lost but detail: the next request has the
    totals since the start.

    It sends for as long as the `with` block runs, and once more at the end,
    waiting for that for up to a second. Without `with`, Mojo destroys the
    sender right after its last use, and that ends the sending too. Copies
    share the thread.
    """

    var _shared: _StatePtr
    var _thread: ArcPointer[BackgroundThread[_State, _send_until_stopped]]

    def __init__(
        out self,
        service: String,
        *,
        endpoint: String = "",
        headers: Dict[String, String] = {},
        interval: Float64 = 15,
        registry: RegistryChoice = .default,
    ) raises OtlpError:
        """Starts to send metrics.

        Args:
            service: The name of your service, which becomes its job in
                Prometheus. Use the same one as for its `Logger` and `Tracer`.
            endpoint: The address of the collector. If it's empty, that's the
                environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else
                `http://localhost:4318`. For Prometheus itself, it's like
                `http://localhost:9090/api/v1/otlp`.
            headers: Headers for each request, such as `Authorization`. If
                there are none, they come from the environment variable
                `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
            interval: The seconds between requests. Grafana expects 15 unless
                its data source says otherwise.
            registry: What to send.

        Raises:
            If the endpoint, a header or the interval isn't valid, or the
            thread can't start.
        """
        if not (interval > 0 and isfinite(interval)):
            raise OtlpError(.invalid_interval, String(interval))
        var client = OtlpClient(.metrics, service, endpoint, headers)
        self._shared = _StatePtr(
            Shared(
                _State(
                    client^,
                    service,
                    registry.resolve(),
                    Int(min(interval, 1e9) * 1e9),
                )
            )
        )
        self._thread = ArcPointer(
            BackgroundThread[_State, _send_until_stopped](self._shared)
        )

    def __enter__(self) -> Self:
        """Returns the sender, which the block keeps.

        Returns:
            The sender.
        """
        return self

    def __exit__(self):
        """Ends the block. The last copy sends the metrics once more."""
        pass

    def flush(self) -> Bool:
        """Sends the metrics now, and waits for the answer.

        Call it before `exit()`, which ends the program without giving the
        sender the time to send them once more.

        Returns:
            Whether they were sent.
        """
        return _send(self._shared)


def _send_until_stopped(shared: _StatePtr):
    # The first time comes early, to notice soon if it doesn't work.
    var next = perf_counter_ns() + min(
        shared[].state.interval_ns, 1_000_000_000
    )
    while not shared[].is_stopping():
        if perf_counter_ns() < next:
            sleep(0.05)
            continue
        _ = _send(shared)
        next = max(next + shared[].state.interval_ns, perf_counter_ns())
    _ = _send(shared)


def _send(shared: _StatePtr) -> Bool:
    var log = shared[].state.log.lock()
    var now = unix_time()
    var items = List[String]()
    var size = 0
    var families = shared[].state.registry.gather()
    for i in range(len(families)):
        if len(families[i].metrics) > 0:
            items.append(metric_to_otlp(families[i], now))
            size += items[len(items) - 1].byte_length()
        if len(items) == 0:
            continue
        if size < _max_request_bytes and i < len(families) - 1:
            continue
        var result = shared[].state.client.send(items)
        if not result.is_sent:
            log[].failed(result.error, will_retry=result.can_retry)
            return False
        log[].sent(result.error)
        items = []
        size = 0
    return True
