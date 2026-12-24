"""The OpenMetrics text format, version 1.0."""

from .family import Exemplar, Metric, MetricFamily, MetricType
from .text import format_value, write_escaped, write_sample

comptime openmetrics_content_type = (
    "application/openmetrics-text; version=1.0.0; charset=utf-8"
)
"""The `Content-Type` of the OpenMetrics format."""


def _format_bound(bound: Float64) -> String:
    # OpenMetrics wants bucket bounds as floats, so 1 is "1.0".
    var text = format_value(bound)
    for c in text.as_bytes():
        if c == Byte(ord(".")) or c == Byte(ord("e")) or c == Byte(ord("I")):
            return text
    return text + ".0"


def _write_exemplar(mut out: String, exemplar: Optional[Exemplar]):
    guard case .some(e) = exemplar else:
        return
    out.write(" # {")
    for i in range(len(e.labels)):
        if i > 0:
            out.write(",")
        out.write(e.labels[i].name, '="')
        write_escaped(out, e.labels[i].value, quotes=True)
        out.write('"')
    out.write("} ", format_value(e.value), " ", format_value(e.timestamp))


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
            le=_format_bound(bucket.bound),
        )
        _write_exemplar(out, bucket.exemplar)
        out.write("\n")
    match type:
        case .histogram | .summary:
            write_sample(
                out, name, "_count", metric.labels, Float64(metric.count)
            )
            out.write("\n")
            write_sample(out, name, "_sum", metric.labels, metric.value)
        case .counter:
            write_sample(out, name, "_total", metric.labels, metric.value)
            _write_exemplar(out, metric.exemplar)
        case .gauge | .untyped:
            write_sample(out, name, "", metric.labels, metric.value)
    out.write("\n")


def encode_openmetrics(families: List[MetricFamily]) -> String:
    """Encodes metric families in the OpenMetrics 1.0 text format.

    A counter's `_total` suffix belongs to its samples here and not to its
    family, so it's moved, or added if the name doesn't have it.

    Args:
        families: The families, such as from `Registry.gather()`.

    Returns:
        The body of a `/metrics` response.
    """
    var out = String()
    for family in families:
        var name = family.name
        if family.type == .counter:
            name = String(family.name.removesuffix("_total"))
        out.write("# HELP ", name, " ")
        write_escaped(out, family.help, quotes=True)
        out.write("\n# TYPE ", name, " ")
        if family.type == .untyped:
            out.write("unknown\n")
        else:
            out.write(family.type, "\n")
        for metric in family.metrics:
            _write_metric(out, name, family.type, metric)
    out.write("# EOF\n")
    return out^
