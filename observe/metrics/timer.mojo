"""Times a block of code into a metric."""

from std.time import perf_counter_ns


trait Observer(Copyable, Deinitable):
    """A metric that can record a measurement."""

    def observe(self, value: Float64):
        """Records a measurement.

        Args:
            value: The measurement.
        """
        ...


struct Timer[M: Observer](Movable):
    """Records how many seconds a `with` block takes.

    The time is recorded even if the block raises. Get one from
    `Histogram.time()`, `Summary.time()` or `Gauge.time()`.

    Parameters:
        M: The type of the metric that records the time.
    """

    var _metric: Self.M
    var _start: Int

    def __init__(out self, metric: Self.M):
        """Creates a timer, and starts it.

        Args:
            metric: Where to record the time.
        """
        self._metric = metric.copy()
        self._start = perf_counter_ns()

    def __enter__(mut self):
        """Starts the timer again."""
        self._start = perf_counter_ns()

    def __exit__(self):
        """Records the time, whether or not the block raised."""
        _ = self.observe_duration()

    def observe_duration(self) -> Float64:
        """Records the seconds since the timer started, and returns them.

        Returns:
            The seconds.
        """
        var seconds = Float64(perf_counter_ns() - self._start) / 1e9
        self._metric.observe(seconds)
        return seconds
