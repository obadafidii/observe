"""The OTLP JSON form of metrics.

- The fields: https://github.com/open-telemetry/opentelemetry-proto/blob/v1.9.0/opentelemetry/proto/metrics/v1/metrics.proto
- How they look in JSON, where 64-bit integers are strings:
  https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding
"""

from std.math import ceildiv, isinf, isnan

from .._json import write_json_string
from .family import (
    Exemplar,
    Label,
    Metric,
    MetricFamily,
    MetricType,
    NativeBucket,
    NativeBuckets,
)

comptime _max_native_buckets = 320
"""The most buckets to write on each side of 0. OTLP lists the empty ones
too, so a few measurements far apart would need thousands."""


def metric_to_otlp(family: MetricFamily, now: Float64) -> String:
    """Returns a family as OTLP JSON.

    Names stay as they are, since a server that wants Prometheus's names adds
    `_total` or a unit only if it's missing.

    Args:
        family: The family.
        now: When it was collected, as Unix time in seconds.
    """
    var out = String(capacity_bytes=512)
    out.write('{"name":')
    write_json_string(out, family.name)
    out.write(',"description":')
    write_json_string(out, family.help)
    out.write(',"unit":"', _unit(family.name), '"')
    # 2 is AGGREGATION_TEMPORALITY_CUMULATIVE, so each value is the total since
    # the start:
    # https://github.com/open-telemetry/opentelemetry-proto/blob/v1.9.0/opentelemetry/proto/metrics/v1/metrics.proto#L360
    match family.type:
        case .counter:
            out.write(',"sum":{"aggregationTemporality":2,"isMonotonic":true,')
        case .gauge | .untyped:
            out.write(',"gauge":{')
        case .histogram:
            if family.is_native:
                out.write(',"exponentialHistogram":{')
            else:
                out.write(',"histogram":{')
            out.write('"aggregationTemporality":2,')
        case .summary:
            out.write(',"summary":{')
    out.write('"dataPoints":[')
    for i in range(len(family.metrics)):
        if i > 0:
            out.write(",")
        _write_point(out, family, family.metrics[i], _nanos(now))
    out.write("]}}")
    return out^


def _unit(name: String) -> StaticString:
    """Returns the unit in a metric's name, as OTLP writes it."""
    var base = name.removesuffix("_total")
    if base.endswith("_seconds"):
        return "s"
    if base.endswith("_bytes"):
        return "By"
    return ""


def _nanos(seconds: Float64) -> Int:
    return Int(seconds * 1e9)


def _write_number(mut out: String, value: Float64):
    if isnan(value):
        out.write('"NaN"')
    elif isinf(value):
        out.write('"Infinity"' if value > 0 else '"-Infinity"')
    else:
        out.write(value)


def _write_point(
    mut out: String, family: MetricFamily, metric: Metric, now: Int
):
    out.write('{"timeUnixNano":"', now, '"')
    if case .some(created) = metric.created:
        out.write(',"startTimeUnixNano":"', _nanos(created), '"')
    if len(metric.labels) > 0:
        out.write(',"attributes":')
        _write_labels(out, metric.labels)
    match family.type:
        case .counter | .gauge | .untyped:
            out.write(',"asDouble":')
            _write_number(out, metric.value)
            if case .some(exemplar) = metric.exemplar:
                _write_exemplars(out, [exemplar.copy()])
        case .histogram | .summary:
            out.write(',"count":"', metric.count, '","sum":')
            _write_number(out, metric.value)
            if case .some(native) = metric.native:
                _write_native(out, native)
            elif family.type == .histogram:
                _write_buckets(out, metric)
    out.write("}")


def _write_labels(mut out: String, labels: List[Label]):
    out.write("[")
    for i in range(len(labels)):
        if i > 0:
            out.write(",")
        out.write('{"key":')
        write_json_string(out, labels[i].name)
        out.write(',"value":{"stringValue":')
        write_json_string(out, labels[i].value)
        out.write("}}")
    out.write("]")


def _write_exemplars(mut out: String, exemplars: List[Exemplar]):
    if len(exemplars) == 0:
        return
    out.write(',"exemplars":[')
    for i in range(len(exemplars)):
        ref exemplar = exemplars[i]
        if i > 0:
            out.write(",")
        out.write('{"timeUnixNano":"', _nanos(exemplar.timestamp))
        out.write('","asDouble":')
        _write_number(out, exemplar.value)
        var others = List[Label]()
        for label in exemplar.labels:
            # The IDs have their own fields, which take only valid ones.
            if label.name == "trace_id" and _is_hex(label.value, 32):
                out.write(',"traceId":"', label.value, '"')
            elif label.name == "span_id" and _is_hex(label.value, 16):
                out.write(',"spanId":"', label.value, '"')
            else:
                others.append(label.copy())
        if len(others) > 0:
            out.write(',"filteredAttributes":')
            _write_labels(out, others)
        out.write("}")
    out.write("]")


def _is_hex(text: String, length: Int) -> Bool:
    if text.byte_length() != length:
        return False
    for c in text.as_bytes():
        var is_digit = c >= Byte(ord("0")) and c <= Byte(ord("9"))
        var lower = c | 0x20
        if not is_digit and not (
            lower >= Byte(ord("a")) and lower <= Byte(ord("f"))
        ):
            return False
    return True


def _write_buckets(mut out: String, metric: Metric):
    """Writes the buckets of a classic histogram. Prometheus counts each
    measurement in every bucket above it too, and OTLP only in its own:
    https://opentelemetry.io/docs/specs/otel/metrics/data-model/#histogram
    """
    var bounds = String()
    var counts = String()
    var exemplars = List[Exemplar]()
    var previous = UInt64(0)
    for bucket in metric.buckets:
        if counts.byte_length() > 0:
            counts.write(",")
        counts.write('"', bucket.count - previous, '"')
        previous = bucket.count
        if not isinf(bucket.bound):
            if bounds.byte_length() > 0:
                bounds.write(",")
            bounds.write(bucket.bound)
        if case .some(exemplar) = bucket.exemplar:
            exemplars.append(exemplar.copy())
    out.write(',"explicitBounds":[', bounds, '],"bucketCounts":[', counts, "]")
    _write_exemplars(out, exemplars)


def _write_native(mut out: String, native: NativeBuckets):
    """Writes the buckets of a native histogram, which OTLP calls exponential.
    Prometheus's schema is the same number as OTLP's scale.

    - https://opentelemetry.io/docs/specs/otel/metrics/data-model/#exponentialhistogram
    - https://prometheus.io/docs/specs/native_histograms/#schema
    """
    var scale = native.schema
    var positive = native.positive.copy()
    var negative = native.negative.copy()
    while (
        _width(positive) > _max_native_buckets
        or _width(negative) > _max_native_buckets
    ):
        scale -= 1
        positive = _merge(positive)
        negative = _merge(negative)
    out.write(',"scale":', scale, ',"zeroCount":"', native.zero_count, '"')
    out.write(',"zeroThreshold":', native.zero_threshold)
    _write_side(out, "positive", positive)
    _write_side(out, "negative", negative)
    _write_exemplars(out, native.exemplars)


def _width(buckets: List[NativeBucket]) -> Int:
    """Returns how many buckets there are from the first to the last."""
    if len(buckets) == 0:
        return 0
    return buckets[len(buckets) - 1].index - buckets[0].index + 1


def _merge(buckets: List[NativeBucket]) -> List[NativeBucket]:
    """Returns the buckets at half the resolution, which is one scale less.
    Each new bucket covers exactly two old ones:
    https://opentelemetry.io/docs/specs/otel/metrics/data-model/#exponential-scale
    """
    var out = List[NativeBucket]()
    for bucket in buckets:
        # 1 and 2 become 1, and 3 and 4 become 2.
        var index = ceildiv(bucket.index, 2)
        if len(out) > 0 and out[len(out) - 1].index == index:
            out[len(out) - 1].count += bucket.count
        else:
            out.append(NativeBucket(index, bucket.count))
    return out^


def _write_side(
    mut out: String, name: StaticString, buckets: List[NativeBucket]
):
    if len(buckets) == 0:
        return
    # Prometheus numbers a bucket by its upper bound, and OTLP by its lower
    # one. So the same bucket has a number that is one less in OTLP:
    # - https://prometheus.io/docs/specs/native_histograms/#opentelemetry-interoperability
    # - https://opentelemetry.io/docs/specs/otel/metrics/data-model/#exponential-buckets
    var first = buckets[0].index
    var offset = first - 1
    out.write(',"', name, '":{"offset":', offset, ',"bucketCounts":[')
    var next_index = first
    for bucket in buckets:
        while next_index < bucket.index:
            out.write('"0",')
            next_index += 1
        out.write('"', bucket.count, '"')
        next_index += 1
        if next_index <= buckets[len(buckets) - 1].index:
            out.write(",")
    out.write("]}")
