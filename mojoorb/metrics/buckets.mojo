"""Bucket layouts for histograms."""

from std.math import isinf, isnan

from .errors import MetricError


def default_buckets() -> List[Float64]:
    """Returns the default buckets that other Prometheus clients use: 5 ms to
    10 s, suited to the latency of a network service.

    Returns:
        The bounds, in seconds.
    """
    return [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0]


def linear_buckets(
    start: Float64, width: Float64, count: Int
) raises MetricError -> List[Float64]:
    """Returns `count` buckets, each `width` wide, the first ending at `start`.

    The `+Inf` bucket is not counted, since histograms always add it.

    Args:
        start: The upper bound of the first bucket.
        width: The width of each bucket.
        count: The number of buckets.

    Returns:
        The bounds.

    Raises:
        If `count` or `width` isn't positive.
    """
    if count < 1:
        raise MetricError(
            .invalid_buckets, "linear_buckets needs a positive count"
        )
    if not width > 0:
        raise MetricError(
            .invalid_buckets, "linear_buckets needs a positive width"
        )
    var out = List[Float64](capacity=count)
    for i in range(count):
        out.append(start + width * Float64(i))
    return out^


def exponential_buckets(
    start: Float64, factor: Float64, count: Int
) raises MetricError -> List[Float64]:
    """Returns `count` buckets, the first ending at `start` and each one
    ending `factor` times higher than the last.

    The `+Inf` bucket is not counted, since histograms always add it.

    Args:
        start: The upper bound of the first bucket.
        factor: How many times higher each bound is than the one before.
        count: The number of buckets.

    Returns:
        The bounds.

    Raises:
        If `count` or `start` isn't positive, or `factor` isn't above 1.
    """
    if count < 1:
        raise MetricError(
            .invalid_buckets, "exponential_buckets needs a positive count"
        )
    if not start > 0:
        raise MetricError(
            .invalid_buckets, "exponential_buckets needs a positive start"
        )
    if not factor > 1:
        raise MetricError(
            .invalid_buckets, "exponential_buckets needs a factor above 1"
        )
    var out = List[Float64](capacity=count)
    var bound = start
    for _ in range(count):
        out.append(bound)
        bound *= factor
    return out^


def _checked_buckets(
    var buckets: List[Float64],
) raises MetricError -> List[Float64]:
    """Checks that bounds strictly increase, and drops a final `+Inf`."""
    if len(buckets) > 0:
        var last = buckets[len(buckets) - 1]
        if isinf(last) and last > 0:
            _ = buckets.pop()
    for i in range(len(buckets)):
        if isnan(buckets[i]) or isinf(buckets[i]):
            raise MetricError(.invalid_buckets, "bounds must be finite")
        if i > 0 and not buckets[i] > buckets[i - 1]:
            raise MetricError(.invalid_buckets, "bounds must strictly increase")
    return buckets^
