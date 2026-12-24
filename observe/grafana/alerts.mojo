"""Prometheus alerting rules, generated from a registry."""

from std.math import isfinite

from ..metrics.family import MetricFamily
from ..metrics.registry import RegistryChoice
from ..metrics.text import format_value
from .._json import json_string
from ._files import check_text, save_text
from ._queries import Scope, error_ratio, quantile, status_label
from ._words import is_timestamp, pascal_case, title, unit
from .errors import AlertError, FileError


enum _Severity(Equatable, ImplicitlyCopyable):
    case warning
    case critical


@fieldwise_init
struct _Rule(Copyable):
    var name: String
    var expr: String
    var wait: String
    """How long the condition has to hold."""
    var severity: _Severity
    var summary: String


struct AlertRules(Copyable):
    """Prometheus alerting rules for the metrics in a registry.

    Some conditions are bad for any service, so it starts with rules for them:

    - An instance is down, or the whole job is missing.
    - More than 5% of a counter with a label such as `status` are errors.
    - The process is close to its file descriptor limit.

    The rest need a threshold that only you know:

    ```mojo
    var alerts = AlertRules(job="checkout")
    alerts.slow("request_duration_seconds", above=0.5)
    alerts.above("queue_depth", 100)
    alerts.stale("backup_last_success_timestamp_seconds", after=86400)
    alerts.save("checkout.rules.yml")
    ```

    Each checks that the metric exists, so renaming it can't silently break
    its alert. Load the file with `rule_files` in Prometheus. Grafana shows the
    alerts through its Prometheus data source.
    """

    var _job: String
    var _families: List[MetricFamily]
    var _rules: List[_Rule]

    def __init__(out self, *, job: String, registry: RegistryChoice = .default):
        """Creates the rules that need no thresholds.

        Args:
            job: The name of the service's job in Prometheus.
            registry: The registry to read.
        """
        self._job = job
        self._rules = []
        var source = registry.resolve()
        self._families = source.gather()

        # Those that send OTLP have no `up`.
        var up = self._scope().select("up")
        var target = self._scope().select("target_info")
        self._rules.append(
            _Rule(
                "InstanceDown",
                String(t"{up} == 0"),
                "5m",
                .critical,
                "{{ $labels.instance }} can't be scraped",
            )
        )
        self._rules.append(
            _Rule(
                "JobMissing",
                String(t"absent({up}) and absent({target})"),
                "5m",
                .critical,
                String(t"Prometheus has no instances of {job}"),
            )
        )
        for family in self._families:
            if case .some(label) = status_label(family):
                var ratio = error_ratio(family, label, self._scope())
                self._rules.append(
                    _Rule(
                        pascal_case(family.name) + "Failing",
                        String(t"{ratio} > 0.05"),
                        "10m",
                        .critical,
                        "{{ $value | humanizePercentage }} of "
                        + family.name
                        + " are errors",
                    )
                )
        if "process_open_fds" in source.names():
            var open_fds = self._scope().select("process_open_fds")
            var max_fds = self._scope().select("process_max_fds")
            self._rules.append(
                _Rule(
                    "FileDescriptorsRunningOut",
                    String(t"{open_fds} / {max_fds} > 0.8"),
                    "10m",
                    .warning,
                    (
                        "{{ $labels.instance }} uses {{ $value |"
                        " humanizePercentage }} of its file descriptors"
                    ),
                )
            )

    def slow(
        mut self,
        histogram: String,
        *,
        above: Float64,
        quantile: Float64 = 0.95,
        wait: String = "10m",
    ) raises AlertError:
        """Warns when a quantile of a histogram is above a limit.

        For a `NativeHistogram`, this never fires unless Prometheus has
        `scrape_native_histograms: true`.

        Args:
            histogram: The name of the histogram.
            above: The limit, in the histogram's unit.
            quantile: Which quantile, from 0 to 1.
            wait: How long it has to stay above, such as `10m`.

        Raises:
            If there is no such histogram, or a number can't be used.
        """
        var family = self._find(histogram)
        if family.type != .histogram:
            raise AlertError(
                .wrong_type, String(t"{histogram} isn't a histogram")
            )
        _check(above)
        if not (quantile > 0 and quantile < 1):
            raise AlertError(.invalid_threshold, String(t"quantile {quantile}"))
        var expr = _quantile(family, quantile, self._scope())
        self._rules.append(
            _Rule(
                pascal_case(histogram) + "Slow",
                String(t"{expr} > {format_value(above)}"),
                wait,
                .warning,
                String(t"Quantile {quantile} of {histogram} is ")
                + (
                    "{{ $value | humanizeDuration }}" if unit(histogram)
                    == "s" else "{{ $value | humanize }}"
                ),
            )
        )

    def above(
        mut self, gauge: String, limit: Float64, *, wait: String = "10m"
    ) raises AlertError:
        """Warns when a gauge is above a limit.

        Args:
            gauge: The name of the gauge.
            limit: The limit.
            wait: How long it has to stay above, such as `10m`.

        Raises:
            If there is no such gauge, or the limit can't be used.
        """
        self._compare(gauge, limit, wait, is_above=True)

    def below(
        mut self, gauge: String, limit: Float64, *, wait: String = "10m"
    ) raises AlertError:
        """Warns when a gauge is below a limit.

        Args:
            gauge: The name of the gauge.
            limit: The limit.
            wait: How long it has to stay below, such as `10m`.

        Raises:
            If there is no such gauge, or the limit can't be used.
        """
        self._compare(gauge, limit, wait, is_above=False)

    def stale(mut self, gauge: String, *, after: Float64) raises AlertError:
        """Warns when the time in a gauge is too long ago, such as the last
        success of a backup.

        Args:
            gauge: The name of a gauge that holds a Unix time.
            after: How many seconds ago is too long.

        Raises:
            If there is no such gauge, its name doesn't end in
            `_timestamp_seconds` or `_time_seconds`, or `after` can't be used.
        """
        var family = self._find(gauge)
        if not is_timestamp(family):
            raise AlertError(
                .wrong_type, String(t"{gauge} isn't a gauge that holds a time")
            )
        _check(after)
        self._rules.append(
            _Rule(
                pascal_case(gauge) + "Stale",
                String(
                    t"time() - {self._scope().select(gauge)} >"
                    t" {format_value(after)}"
                ),
                "0m",
                .warning,
                title(gauge) + " was {{ $value | humanizeDuration }} ago",
            )
        )

    def to_yaml(self) -> String:
        """Returns the rules as a Prometheus rule file.

        Returns:
            The YAML.
        """
        var out = String(
            "groups:\n  - name: ", json_string(self._job), "\n    rules:\n"
        )
        for rule in self._rules:
            # A JSON string is also a YAML string.
            out.write("      - alert: ", rule.name, "\n")
            out.write("        expr: ", json_string(rule.expr), "\n")
            out.write("        for: ", rule.wait, "\n")
            out.write("        labels:\n          severity: ")
            match rule.severity:
                case .warning:
                    out.write("warning\n")
                case .critical:
                    out.write("critical\n")
            out.write("          service: ", json_string(self._job), "\n")
            out.write("        annotations:\n          summary: ")
            out.write(json_string(rule.summary), "\n")
        return out^

    def save(self, path: String, *, overwrite: Bool = False) raises FileError:
        """Writes the rules to a file, to commit and review like code.

        This does nothing if the file is already the same.

        Args:
            path: The file.
            overwrite: Whether to replace a file with other content, which
                loses any edits to it.

        Raises:
            If the file has other content and `overwrite` is false, or it
            can't be written.
        """
        save_text(path, self.to_yaml(), overwrite=overwrite)

    def check(self, path: String) raises FileError:
        """Checks that a saved file is what `save()` would write now.

        Run it in CI, to catch a change to the metrics that someone forgot to
        generate the file for.

        Args:
            path: The file.

        Raises:
            If the file is missing, differs or can't be read.
        """
        check_text(path, self.to_yaml())

    def _scope(self) -> Scope:
        return Scope(String(t"job={json_string(self._job)}"), "5m")

    def _find(self, name: String) raises AlertError -> MetricFamily:
        for family in self._families:
            if family.name == name:
                return family.copy()
        raise AlertError(.unknown_metric, name)

    def _compare(
        mut self, gauge: String, limit: Float64, wait: String, *, is_above: Bool
    ) raises AlertError:
        var family = self._find(gauge)
        if family.type != .gauge:
            raise AlertError(.wrong_type, String(t"{gauge} isn't a gauge"))
        _check(limit)
        var sign = ">" if is_above else "<"
        self._rules.append(
            _Rule(
                pascal_case(gauge) + ("High" if is_above else "Low"),
                String(
                    t"{self._scope().select(gauge)} {sign} {format_value(limit)}"
                ),
                wait,
                .warning,
                String(
                    t"{gauge} is {{{{ $value }}}} on"
                    t" {{{{ $labels.instance }}}}, and the limit is"
                    t" {format_value(limit)}"
                ),
            )
        )


def _quantile(family: MetricFamily, q: Float64, scope: Scope) -> String:
    # `AlertRules.slow` has an argument with the name of the function.
    return quantile(family, q, scope)


def _check(threshold: Float64) raises AlertError:
    if not isfinite(threshold):
        raise AlertError(.invalid_threshold, String(threshold))
