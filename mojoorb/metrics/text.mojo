"""The Prometheus text exposition format, version 0.0.4."""

from std.math import isinf, isnan

from .family import Label, Metric, MetricFamily, MetricType

comptime text_content_type = "text/plain; version=0.0.4; charset=utf-8"
"""The `Content-Type` of the text format."""


@doc_hidden
def format_value(value: Float64) -> String:
    """Formats a sample value or bucket bound: `NaN`, `+Inf` and `-Inf` for
    the special values, and integers without a trailing `.0`."""
    if isnan(value):
        return "NaN"
    if isinf(value):
        return "+Inf" if value > 0 else "-Inf"
    # Every integer below 2**53 is exact in a Float64.
    if abs(value) < 9007199254740992.0 and value == Float64(Int(value)):
        return String(Int(value))
    return String(value)


@doc_hidden
def write_escaped(mut out: String, text: String, *, quotes: Bool):
    """Appends `text` with backslashes and newlines escaped, and quotes too if
    asked."""
    # Every byte that needs an escape is ASCII, so splitting around them
    # never cuts a UTF-8 sequence.
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        var c = bytes[i]
        var escape: StaticString
        if c == Byte(ord("\\")):
            escape = "\\\\"
        elif c == Byte(ord("\n")):
            escape = "\\n"
        elif quotes and c == Byte(ord('"')):
            escape = '\\"'
        else:
            continue
        out.write(text[byte=start:i], escape)
        start = i + 1
    out.write(text[byte = start : len(bytes)])


@doc_hidden
def write_sample(
    mut out: String,
    name: String,
    suffix: StaticString,
    labels: List[Label],
    value: Float64,
    *,
    le: String = "",
):
    """Appends a sample, without the newline that ends it. `le` adds a bucket
    bound to the labels."""
    out.write(name, suffix)
    var separator: StaticString = "{"
    for label in labels:
        out.write(separator, label.name, '="')
        write_escaped(out, label.value, quotes=True)
        out.write('"')
        separator = ","
    if le.byte_length() > 0:
        out.write(separator, 'le="', le, '"')
        separator = ","
    if separator == ",":
        out.write("}")
    out.write(" ", format_value(value))


def _write_metric(
    mut out: String, name: String, type: MetricType, metric: Metric
):
    for bucket in metric.buckets:
        write_sample(
            out,
            name,
            "_bucket",
            metric.labels,
            Float64(bucket.count),
            le=format_value(bucket.bound),
        )
        out.write("\n")
    match type:
        case .histogram | .summary:
            write_sample(out, name, "_sum", metric.labels, metric.value)
            out.write("\n")
            write_sample(
                out, name, "_count", metric.labels, Float64(metric.count)
            )
        case .counter | .gauge | .untyped:
            write_sample(out, name, "", metric.labels, metric.value)
    out.write("\n")


def encode_text(families: List[MetricFamily]) -> String:
    """Encodes metric families in the Prometheus text format.

    The format has no exemplars or native buckets, so those are left out.

    Args:
        families: The families, such as from `Registry.gather()`.

    Returns:
        The body of a `/metrics` response.
    """
    var out = String()
    for family in families:
        out.write("# HELP ", family.name, " ")
        write_escaped(out, family.help, quotes=False)
        out.write("\n# TYPE ", family.name, " ", family.type, "\n")
        for metric in family.metrics:
            _write_metric(out, family.name, family.type, metric)
    return out^
