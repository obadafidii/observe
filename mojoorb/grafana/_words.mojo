"""Titles and units, read from metric names."""

from ..metrics.family import MetricFamily

comptime _acronyms: List[StaticString] = [
    "api",
    "cpu",
    "db",
    "dns",
    "gpu",
    "grpc",
    "http",
    "id",
    "io",
    "ip",
    "rpc",
    "sql",
    "tcp",
    "tls",
    "udp",
    "url",
]
comptime _suffixes: List[StaticString] = [
    "_total",
    "_timestamp_seconds",
    "_time_seconds",
    "_seconds",
    "_bytes",
    "_ratio",
    "_celsius",
]


def base_name(name: String) -> String:
    """Returns a metric name without its unit and `_total`."""
    var out = name
    for suffix in materialize[_suffixes]():
        if out.endswith(suffix) and out.byte_length() > suffix.byte_length():
            out = String(name.removesuffix(suffix)) if out == name else String(
                out.copy().removesuffix(suffix)
            )
    return out^


def _words(name: String) -> List[String]:
    var out = List[String]()
    for part in name.replace(":", "_").split("_"):
        if part.byte_length() == 0:
            continue
        var word = String(part).lower()
        for acronym in materialize[_acronyms]():
            if word == acronym:
                word = word.upper()
                break
        out.append(word^)
    return out^


def _capitalized(word: String) -> String:
    var first = String(word[byte=0]).upper()
    return first + String(word[byte=1:])


def shared_prefix(names: List[String]) -> String:
    """Returns the first word that every name starts with, such as `shop_`, or
    nothing if they differ or there is only one name."""
    if len(names) < 2:
        return ""
    var prefix = String(names[0].split("_")[0]) + "_"
    for name in names:
        # Something has to be left to name the metric by.
        if not base_name(name).startswith(prefix):
            return ""
    return prefix


def title(name: String, prefix: String = "") -> String:
    """Returns a title, so `http_requests_total` becomes `HTTP requests`.

    `prefix` is left out, since it says nothing if every metric has it.
    """
    var words = _words(base_name(String(name.removeprefix(prefix))))
    if len(words) == 0:
        return name
    words[0] = _capitalized(words[0])
    return " ".join(words)


def pascal_case(name: String) -> String:
    """Returns the start of an alert name, such as `HTTPRequests`."""
    var out = String()
    for word in _words(base_name(name)):
        out.write(_capitalized(word))
    return out^


def is_timestamp(family: MetricFamily) -> Bool:
    """Returns whether a gauge holds a Unix time."""
    return family.type == .gauge and (
        family.name.endswith("_timestamp_seconds")
        or family.name.endswith("_time_seconds")
    )


def unit(name: StringSpan) -> StaticString:
    """Returns the Grafana unit of a metric's value."""
    if name.endswith("_seconds"):
        return "s"
    if name.endswith("_bytes"):
        return "bytes"
    if name.endswith("_ratio"):
        return "percentunit"
    if name.endswith("_celsius"):
        return "celsius"
    return "short"


def rate_unit(name: StringSpan) -> StaticString:
    """Returns the Grafana unit of a counter's rate."""
    var base = name.removesuffix("_total")
    if base.endswith("_seconds"):
        return "percentunit"  # Seconds per second.
    if base.endswith("_bytes"):
        return "Bps"
    if "request" in base:
        return "reqps"
    return "ops"
