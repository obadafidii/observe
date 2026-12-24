"""PromQL for each type of metric."""

from ..metrics.family import MetricFamily

comptime status_labels: List[StaticString] = [
    "status",
    "code",
    "status_code",
    "http_status",
    "http_status_code",
    "http_response_status_code",
]
"""Label names that usually hold the outcome of a request."""

comptime error_values = "5..|error|failed"
"""Matches the values of those labels that mean the service failed."""


@fieldwise_init
struct Scope(Copyable):
    """Which series a query reads, and over what window it takes rates."""

    var filter: String
    """Label matchers, without braces."""
    var window: String
    """The range of a rate, such as `5m` or `$__rate_interval`."""

    def select(self, name: StringSpan, extra: String = "") -> String:
        """Returns a selector for the series called `name`."""
        var separator = (
            "," if self.filter.byte_length() > 0
            and extra.byte_length() > 0 else ""
        )
        return String(t"{name}{{{self.filter}{separator}{extra}}}")


def instances(scope: Scope) -> String:
    """Returns how many instances are up. Prometheus writes `up` for those it
    scrapes, and `target_info` for those that send OTLP."""
    var scraped = scope.select("up")
    var sending = scope.select("target_info")
    return String(t"sum(max by (job, instance) ({scraped} or {sending}))")


def _by(labels: List[String]) -> String:
    return String(t" by ({', '.join(labels)}) ") if len(labels) > 0 else ""


def counter_rate(
    family: MetricFamily,
    scope: Scope,
    by: List[String] = [],
    extra: String = "",
) -> String:
    """Returns the total rate of a counter."""
    var selector: String
    if family.name.endswith("_total"):
        selector = scope.select(family.name, extra)
    else:
        # OpenMetrics adds the suffix and the other formats don't, so the
        # stored name depends on how Prometheus scrapes it.
        var name = String(t'__name__=~"{family.name}(_total)?"')
        if extra.byte_length() > 0:
            name.write(",", extra)
        selector = scope.select("", name)
    return String(t"sum{_by(by)}(rate({selector}[{scope.window}]))")


def error_ratio(family: MetricFamily, label: String, scope: Scope) -> String:
    """Returns the share of a counter whose `label` means failure, which is 0
    and not absent when nothing failed."""
    var errors = counter_rate(
        family, scope, extra=String(t'{label}=~"{error_values}"')
    )
    return String(t"({errors} or vector(0)) / {counter_rate(family, scope)}")


def quantile(
    family: MetricFamily,
    q: Float64,
    scope: Scope,
    var by: List[String] = [],
) -> String:
    """Returns a quantile of a histogram."""
    var name = family.name
    if not family.is_native:
        name += "_bucket"
        by.append("le")
    var rate = String(t"rate({scope.select(name)}[{scope.window}])")
    return String(t"histogram_quantile({q}, sum{_by(by)}({rate}))")


def mean(family: MetricFamily, scope: Scope, by: List[String] = []) -> String:
    """Returns the average measurement of a summary."""
    var total = scope.select(family.name + "_sum")
    var count = scope.select(family.name + "_count")
    return String(
        t"sum{_by(by)}(rate({total}[{scope.window}])) /"
        t" sum{_by(by)}(rate({count}[{scope.window}]))"
    )


def status_label(family: MetricFamily) -> Optional[String]:
    """Returns the label of a counter that tells failures apart, if any."""
    if family.type != .counter:
        return None
    for name in family.label_names:
        for candidate in materialize[status_labels]():
            if name == candidate:
                return name
    return None
