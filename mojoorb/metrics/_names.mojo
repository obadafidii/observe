"""Metric and label name rules from the Prometheus data model."""

from .errors import MetricError


def _is_alpha(c: Byte) -> Bool:
    return (
        (c >= Byte(ord("a")) and c <= Byte(ord("z")))
        or (c >= Byte(ord("A")) and c <= Byte(ord("Z")))
        or c == Byte(ord("_"))
    )


def _is_digit(c: Byte) -> Bool:
    return c >= Byte(ord("0")) and c <= Byte(ord("9"))


def is_valid_metric_name(name: StringSpan) -> Bool:
    """Returns whether `name` matches `[a-zA-Z_:][a-zA-Z0-9_:]*`."""
    var bytes = name.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var c = bytes[i]
        if _is_alpha(c) or c == Byte(ord(":")) or (i > 0 and _is_digit(c)):
            continue
        return False
    return True


def is_valid_label_name(name: StringSpan) -> Bool:
    """Returns whether `name` matches `[a-zA-Z_][a-zA-Z0-9_]*` and does not
    start with `__`, which Prometheus reserves for internal use."""
    var bytes = name.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var c = bytes[i]
        if _is_alpha(c) or (i > 0 and _is_digit(c)):
            continue
        return False
    if len(bytes) >= 2:
        return not (bytes[0] == Byte(ord("_")) and bytes[1] == Byte(ord("_")))
    return True


def build_name(namespace: String, subsystem: String, name: String) -> String:
    """Joins the non-empty parts of a metric name with underscores."""
    var out = String()
    if namespace.byte_length() > 0:
        out.write(namespace, "_")
    if subsystem.byte_length() > 0:
        out.write(subsystem, "_")
    out.write(name)
    return out^


struct Desc(Copyable):
    """The validated name and help text that a metric's children share."""

    var name: String
    var help: String

    def __init__(
        out self,
        name: String,
        help: String,
        namespace: String,
        subsystem: String,
    ) raises MetricError:
        self.name = build_name(namespace, subsystem, name)
        self.help = help
        if not is_valid_metric_name(self.name):
            raise MetricError(.invalid_name, self.name)
