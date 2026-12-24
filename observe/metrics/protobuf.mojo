"""The Prometheus protobuf format: `io.prometheus.client.MetricFamily`
messages, each after its length.

It's the only format of the three that carries native histograms.
"""

from std.math import floor, isinf
from std.memory import bitcast

from .family import (
    Exemplar,
    Label,
    Metric,
    MetricFamily,
    MetricType,
    NativeBucket,
)

comptime protobuf_content_type = (
    "application/vnd.google.protobuf; proto=io.prometheus.client.MetricFamily;"
    " encoding=delimited"
)
"""The `Content-Type` of the protobuf format."""

# Wire types.
comptime _varint = 0
comptime _fixed64 = 1
comptime _length = 2


struct _Message(Movable):
    """Builds one protobuf message."""

    var bytes: List[Byte]

    def __init__(out self):
        self.bytes = List[Byte]()

    def into_bytes(deinit self) -> List[Byte]:
        return self.bytes^

    def _varint(mut self, var value: UInt64):
        while value >= 0x80:
            self.bytes.append(Byte(value & 0x7F) | 0x80)
            value >>= 7
        self.bytes.append(Byte(value))

    def _tag(mut self, field: Int, wire_type: Int):
        self._varint(UInt64(field << 3 | wire_type))

    def uint(mut self, field: Int, value: UInt64):
        self._tag(field, _varint)
        self._varint(value)

    def sint(mut self, field: Int, value: Int):
        self._tag(field, _varint)
        self._varint(_zigzag(value))

    def double(mut self, field: Int, value: Float64):
        self._tag(field, _fixed64)
        var bits = bitcast[DType.uint64](value)
        for _ in range(8):
            self.bytes.append(Byte(bits & 0xFF))
            bits >>= 8

    def string(mut self, field: Int, value: String):
        self._tag(field, _length)
        self._varint(UInt64(value.byte_length()))
        self.bytes.extend(value.as_bytes())

    def message(mut self, field: Int, value: _Message):
        self._tag(field, _length)
        self.delimited(value)

    def delimited(mut self, value: _Message):
        """Appends a message after its length."""
        self._varint(UInt64(len(value.bytes)))
        self.bytes.extend(Span(value.bytes))


def _zigzag(value: Int) -> UInt64:
    var wide = Int64(value)
    return bitcast[DType.uint64]((wide << 1) ^ (wide >> 63))


def _timestamp(seconds: Float64) -> _Message:
    var whole = floor(seconds)
    var out = _Message()
    out.uint(1, UInt64(whole))
    out.uint(2, UInt64((seconds - whole) * 1e9))
    return out^


def _label(label: Label) -> _Message:
    var out = _Message()
    out.string(1, label.name)
    out.string(2, label.value)
    return out^


def _exemplar(exemplar: Exemplar) -> _Message:
    var out = _Message()
    for label in exemplar.labels:
        out.message(1, _label(label))
    out.double(2, exemplar.value)
    out.message(3, _timestamp(exemplar.timestamp))
    return out^


def _write_native_buckets(
    mut out: _Message,
    buckets: List[NativeBucket],
    *,
    span_field: Int,
    delta_field: Int,
):
    """Writes sparse buckets as spans of consecutive buckets, whose counts are
    each written as the difference from the one before."""
    var offsets = List[Int]()
    var lengths = List[Int]()
    var deltas = List[Int]()
    var previous = 0
    var next_index = 0
    for bucket in buckets:
        var gap = bucket.index - next_index
        # A gap of one or two empty buckets is smaller than another span.
        if len(offsets) == 0 or gap > 2:
            offsets.append(gap)
            lengths.append(0)
            gap = 0
        var last = len(lengths) - 1
        for _ in range(gap):
            deltas.append(-previous)
            previous = 0
        var count = Int(bucket.count)
        deltas.append(count - previous)
        previous = count
        lengths[last] += gap + 1
        next_index = bucket.index + 1

    for i in range(len(offsets)):
        var span = _Message()
        span.sint(1, offsets[i])
        span.uint(2, UInt64(lengths[i]))
        out.message(span_field, span)
    for delta in deltas:
        out.sint(delta_field, delta)


def _histogram(metric: Metric) -> _Message:
    var out = _Message()
    out.uint(1, metric.count)
    out.double(2, metric.value)
    for bucket in metric.buckets:
        # `sample_count` already gives the count of `+Inf`.
        if isinf(bucket.bound) and not bucket.exemplar:
            continue
        var b = _Message()
        b.uint(1, bucket.count)
        b.double(2, bucket.bound)
        if case .some(exemplar) = bucket.exemplar:
            b.message(3, _exemplar(exemplar))
        out.message(3, b)
    if case .some(native) = metric.native:
        out.sint(5, native.schema)
        out.double(6, native.zero_threshold)
        out.uint(7, native.zero_count)
        _write_native_buckets(
            out, native.negative, span_field=9, delta_field=10
        )
        _write_native_buckets(
            out, native.positive, span_field=12, delta_field=13
        )
        # An empty histogram needs an empty span if its zero bucket has no
        # width, or it would look like a classic one.
        if native.zero_threshold == 0 and metric.count == 0:
            var span = _Message()
            span.sint(1, 0)
            span.uint(2, 0)
            out.message(12, span)
        for exemplar in native.exemplars:
            out.message(16, _exemplar(exemplar))
    if case .some(created) = metric.created:
        out.message(15, _timestamp(created))
    return out^


def _metric(metric: Metric, type: MetricType) -> _Message:
    var out = _Message()
    for label in metric.labels:
        out.message(1, _label(label))
    var value = _Message()
    match type:
        case .counter:
            value.double(1, metric.value)
            if case .some(exemplar) = metric.exemplar:
                value.message(2, _exemplar(exemplar))
            if case .some(created) = metric.created:
                value.message(3, _timestamp(created))
            out.message(3, value)
        case .gauge:
            value.double(1, metric.value)
            out.message(2, value)
        case .histogram:
            out.message(7, _histogram(metric))
        case .summary:
            value.uint(1, metric.count)
            value.double(2, metric.value)
            if case .some(created) = metric.created:
                value.message(4, _timestamp(created))
            out.message(4, value)
        case .untyped:
            value.double(1, metric.value)
            out.message(5, value)
    return out^


def _type_number(type: MetricType) -> UInt64:
    match type:
        case .counter:
            return 0
        case .gauge:
            return 1
        case .summary:
            return 2
        case .untyped:
            return 3
        case .histogram:
            return 4


def encode_protobuf(families: List[MetricFamily]) -> List[Byte]:
    """Encodes metric families in the Prometheus protobuf format.

    Args:
        families: The families, such as from `Registry.gather()`.

    Returns:
        The body of a `/metrics` response.
    """
    var out = _Message()
    for family in families:
        var message = _Message()
        message.string(1, family.name)
        message.string(2, family.help)
        message.uint(3, _type_number(family.type))
        for metric in family.metrics:
            message.message(4, _metric(metric, family.type))
        out.delimited(message)
    return out^.into_bytes()
