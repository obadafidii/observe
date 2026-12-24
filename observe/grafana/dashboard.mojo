"""Grafana dashboards, generated from a registry."""

from .._json import JsonWriter
from ..metrics.family import MetricFamily
from ..metrics.registry import RegistryChoice
from ._files import check_text, save_text
from ._panel import Panel, PanelKind, Query, columns, write_datasource
from ._queries import (
    instances,
    Scope,
    counter_rate,
    error_ratio,
    mean,
    quantile,
    status_label,
)
from ._words import (
    is_timestamp,
    rate_unit,
    shared_prefix,
    title,
    unit,
)
from .errors import FileError


struct Dashboard(Copyable):
    """A Grafana dashboard for every metric in a registry.

    The names, types, labels, help texts and units of the metrics decide its
    panels:

    - Counters become rates, split by their labels.
    - Histograms become their 50th, 95th and 99th percentiles.
    - Gauges are shown as they are, and a gauge that holds a time as its age.
    - A counter with a label such as `status` also gives an error rate.
    - Exemplars of histograms show as dots.

    ```mojo
    var dashboard = Dashboard("Checkout", job="checkout")
    dashboard.save("checkout.json")
    ```

    Create it after the metrics, since it only includes those that exist. The
    file works with Grafana's import page and with file provisioning.
    """

    var _title: String
    var _job: String
    var _overview: List[Panel]
    var _traffic: List[Panel]
    var _durations: List[Panel]
    var _state: List[Panel]
    var _custom: List[Panel]
    var _process: List[Panel]
    var _logs: List[Panel]
    var _probe: String
    """A series that every instance has, to list the jobs and instances."""

    def __init__(
        out self,
        title: String,
        *,
        job: String = "",
        logs: Bool = False,
        registry: RegistryChoice = .default,
    ):
        """Creates a dashboard for the metrics in a registry.

        Args:
            title: The dashboard's title. Importing one with the same title
                replaces it.
            job: The Prometheus job to show at first, or empty for all.
            logs: Whether to add the service's logs from Loki, version 3 or
                newer. The `Logger` needs the same name as the job.
            registry: The registry to read.
        """
        self._title = title
        self._job = job
        self._overview = []
        self._traffic = []
        self._durations = []
        self._state = []
        self._custom = []
        self._process = []
        self._logs = _log_panels() if logs else []
        self._probe = '__name__=~"up|target_info"'

        var source = registry.resolve()
        var families = source.gather()
        var names = List[String]()
        for family in families:
            if not family.name.startswith("process_"):
                names.append(family.name)
        var prefix = shared_prefix(names)

        self._add_overview(families, prefix)
        for family in families:
            if family.name.startswith("process_"):
                continue
            match family.type:
                case .counter:
                    self._traffic.append(_counter_panel(family, prefix))
                case .histogram:
                    self._add_histogram(family, prefix)
                case .summary:
                    self._durations.append(_summary_panel(family, prefix))
                case .gauge | .untyped:
                    self._state.append(_gauge_panel(family, prefix))
        self._add_process(source.names())

    def add_panel(
        mut self,
        title: String,
        expr: String,
        *,
        unit: String = "short",
        legend: String = "",
        description: String = "",
    ):
        """Adds a panel for your own query, in a section called Custom.

        Args:
            title: The panel's title.
            expr: The PromQL. Use `$job` and `$instance` to follow the
                dashboard's menus, and `$__rate_interval` as the range of a
                rate.
            unit: The Grafana unit, such as `s`, `bytes` or `percentunit`.
            legend: A template for the names of the series, such as
                `{{method}}`.
            description: The text behind the panel's info icon.
        """
        self._custom.append(
            Panel(
                .time_series,
                title,
                description=description,
                unit=unit,
                queries=[Query(expr, legend)],
            )
        )

    def to_json(self) -> String:
        """Returns the dashboard as JSON.

        Returns:
            The classic dashboard model, which Grafana 10 and later read.
        """
        var json = JsonWriter()
        json.begin_object()
        json.string("title", self._title)
        json.string("uid", _uid(self._title))
        json.begin_array("tags")
        json.string("", "observe")
        json.end_array()
        json.raw("schemaVersion", 41)
        json.string("refresh", "30s")
        json.string("timezone", "browser")
        json.bool("editable", True)
        json.raw("graphTooltip", 1)  # Share the crosshair between panels.
        json.begin_object("time")
        json.string("from", "now-1h")
        json.string("to", "now")
        json.end_object()
        json.begin_object("annotations")
        json.begin_array("list")
        json.end_array()
        json.end_object()
        json.begin_object("templating")
        json.begin_array("list")
        _write_datasource_menu(json, "datasource", "Data source", "prometheus")
        if len(self._logs) > 0:
            _write_datasource_menu(json, "logs", "Logs", "loki")
        _write_menu(
            json,
            "job",
            String(t"label_values({{{self._probe}}}, job)"),
            self._job,
        )
        _write_menu(
            json,
            "instance",
            String(t'label_values({{{self._probe},job=~"$job"}}, instance)'),
            "",
        )
        if len(self._logs) > 0:
            _write_search_box(json)
        json.end_array()
        json.end_object()

        json.begin_array("panels")
        var id = 1
        var y = 0
        _write_section(json, "Overview", self._overview, id, y)
        _write_section(json, "Traffic", self._traffic, id, y)
        _write_section(json, "Durations and sizes", self._durations, id, y)
        _write_section(json, "State", self._state, id, y)
        _write_section(json, "Custom", self._custom, id, y)
        _write_section(json, "Logs", self._logs, id, y)
        _write_section(json, "Process", self._process, id, y)
        json.end_array()
        json.end_object()
        return json^.into_string() + "\n"

    def save(self, path: String, *, overwrite: Bool = False) raises FileError:
        """Writes the dashboard to a file, to commit and review like code.

        This does nothing if the file is already the same.

        Args:
            path: The file.
            overwrite: Whether to replace a file with other content, which
                loses any edits to it.

        Raises:
            If the file has other content and `overwrite` is false, or it
            can't be written.
        """
        save_text(path, self.to_json(), overwrite=overwrite)

    def check(self, path: String) raises FileError:
        """Checks that a saved file is what `save()` would write now.

        Run it in CI, to catch a change to the metrics that someone forgot to
        generate the file for.

        Args:
            path: The file.

        Raises:
            If the file is missing, differs or can't be read.
        """
        check_text(path, self.to_json())

    def _add_overview(mut self, families: List[MetricFamily], prefix: String):
        self._overview.append(
            Panel(
                .stat,
                "Instances up",
                description="How many instances Prometheus hears from.",
                queries=[Query(instances(_scope()), "")],
            )
        )
        # The first counter with a status is the best guess at the main one.
        for family in families:
            guard case .some(label) = status_label(family) else:
                continue
            self._overview.append(
                Panel(
                    .stat,
                    title(family.name, prefix),
                    description=family.help,
                    unit=rate_unit(family.name),
                    queries=[Query(counter_rate(family, _scope()), "")],
                )
            )
            var errors = Panel(
                .stat,
                "Error rate",
                description=String(t"The share of {family.name} that failed."),
                unit="percentunit",
                queries=[Query(error_ratio(family, label, _scope()), "")],
            )
            errors.is_error_ratio = True
            self._overview.append(errors^)
            break
        var main: Optional[Int] = None
        for i in range(len(families)):
            ref name = families[i].name
            if families[i].type != .histogram or unit(name) != "s":
                continue
            # Prefer the one about requests, to match the panels before it.
            if not main or "request" in name:
                main = i
            if "request" in name:
                break
        if case .some(i) = main:
            self._overview.append(
                Panel(
                    .stat,
                    String(t"{title(families[i].name, prefix)}, p95"),
                    description=_help(families[i]),
                    unit="s",
                    queries=[Query(quantile(families[i], 0.95, _scope()), "")],
                )
            )

    def _add_histogram(mut self, family: MetricFamily, prefix: String):
        var name = title(family.name, prefix)
        var percentiles = Panel(
            .time_series,
            name,
            description=_help(family),
            unit=String(unit(family.name)),
            queries=[
                Query(quantile(family, 0.5, _scope()), "p50"),
                Query(quantile(family, 0.95, _scope()), "p95"),
                Query(quantile(family, 0.99, _scope()), "p99"),
            ],
        )
        percentiles.is_percentiles = True
        # The dots of the exemplars would hide lines, so only one panel has
        # them: the split one, if there is one.
        percentiles.has_exemplars = len(family.label_names) == 0
        self._durations.append(percentiles^)
        if len(family.label_names) == 0:
            return
        var by = _split(family)
        var split = Panel(
            .time_series,
            String(t"{name}, p95 by {' and '.join(by)}"),
            description=_help(family),
            unit=String(unit(family.name)),
            queries=[
                Query(quantile(family, 0.95, _scope(), by.copy()), _legend(by))
            ],
        )
        split.has_exemplars = True
        self._durations.append(split^)

    def _add_process(mut self, names: List[String]):
        if "process_cpu_seconds_total" not in names:
            return
        self._probe = '__name__="process_cpu_seconds_total"'
        var cpu = _scope().select("process_cpu_seconds_total")
        var memory = _scope().select("process_resident_memory_bytes")
        var files = _scope().select("process_open_fds")
        var start = _scope().select("process_start_time_seconds")
        self._process = [
            _process_panel(
                "CPU", "percentunit", String(t"rate({cpu}[$__rate_interval])")
            ),
            _process_panel("Memory", "bytes", memory),
            _process_panel("Open file descriptors", "short", files),
            _process_panel("Uptime", "s", String(t"time() - {start}")),
        ]


def _process_panel(title: String, unit: String, expr: String) -> Panel:
    return Panel(
        .time_series, title, unit=unit, queries=[Query(expr, "{{instance}}")]
    )


def _scope() -> Scope:
    return Scope('job=~"$job",instance=~"$instance"', "$__rate_interval")


def _help(family: MetricFamily) -> String:
    """Returns the help text of a histogram, and what its panel needs."""
    if not family.is_native:
        return family.help
    return (
        family.help
        + " Empty unless Prometheus has scrape_native_histograms: true."
    )


def _split(family: MetricFamily) -> List[String]:
    """Returns the labels to split a panel by: at most two, since more make
    too many lines to tell apart."""
    var out = List[String]()
    for name in family.label_names[: min(2, len(family.label_names))]:
        out.append(name)
    return out^


def _legend(labels: List[String]) -> String:
    var out = List[String]()
    for label in labels:
        out.append(String(t"{{{{{label}}}}}"))
    return " ".join(out)


def _counter_panel(family: MetricFamily, prefix: String) -> Panel:
    var by = _split(family)
    return Panel(
        .time_series,
        title(family.name, prefix),
        description=family.help,
        unit=String(rate_unit(family.name)),
        queries=[Query(counter_rate(family, _scope(), by), _legend(by))],
    )


def _log_panels() -> List[Panel]:
    # Loki makes this label from the name that OTLP has, or from `service`.
    var lines = '{service_name=~"$job"} |= `$search`'
    # Show a line of JSON as its message and fields, without what the panel
    # shows anyway, and any other line as it is.
    var fixed_part = (
        '^.*?\\"service\\":\\"[^\\"]*\\"'
        '(,\\"trace_id\\":\\"[^\\"]*\\",\\"span_id\\":\\"[^\\"]*\\")?,?'
    )
    var format = (
        ' | json | drop __error__, __error_details__ | line_format "{{if'
        " .msg}}{{.msg}}  {{regexReplaceAll `"
        + fixed_part
        + '` __line__ `` | trimSuffix `}` | replace `\\"` `` | replace `,`'
        ' `, `}}{{else}}{{__line__}}{{end}}"'
    )
    var volume = Panel(
        .time_series,
        "Log lines by level",
        queries=[
            Query(
                String(
                    t"sum by (detected_level)"
                    t" (count_over_time({lines} [$__auto]))"
                ),
                "{{detected_level}}",
            )
        ],
    )
    volume.is_from_loki = True
    volume.is_by_level = True
    var messages = Panel(
        .logs, "Log lines", queries=[Query(lines + format, "")]
    )
    messages.is_from_loki = True
    return [volume^, messages^]


def _summary_panel(family: MetricFamily, prefix: String) -> Panel:
    var by = _split(family)
    return Panel(
        .time_series,
        String(t"{title(family.name, prefix)}, average"),
        description=family.help,
        unit=String(unit(family.name)),
        queries=[Query(mean(family, _scope(), by), _legend(by))],
    )


def _gauge_panel(family: MetricFamily, prefix: String) -> Panel:
    # Not summed across instances, which would be wrong for a temperature or
    # a ratio.
    var expr = _scope().select(family.name)
    var name = title(family.name, prefix)
    if is_timestamp(family):
        expr = String(t"time() - {expr}")
        name = String(t"{name}, time since")
    var labels = family.label_names.copy()
    labels.append("instance")
    return Panel(
        .time_series,
        name,
        description=family.help,
        unit=String(unit(family.name)),
        queries=[Query(expr, _legend(labels))],
    )


def _write_section(
    mut json: JsonWriter,
    name: StaticString,
    panels: List[Panel],
    mut id: Int,
    mut y: Int,
):
    """Writes a heading and its panels, and moves `id` and `y` past them."""
    if len(panels) == 0:
        return
    Panel(.row, String(name)).write(json, id, 0, y, columns)
    id += 1
    y += 1
    var per_line = 2
    if panels[0].kind == .stat:
        per_line = len(panels)
    elif panels[0].is_from_loki:
        per_line = 1
    var width = columns // per_line
    for i in range(len(panels)):
        var column = i % per_line
        panels[i].write(json, id, column * width, y, width)
        id += 1
        if column == per_line - 1 or i == len(panels) - 1:
            y += panels[i].height()


def _write_datasource_menu(
    mut json: JsonWriter,
    name: StaticString,
    label: StaticString,
    type: StaticString,
):
    json.begin_object()
    json.string("name", name)
    json.string("label", label)
    json.string("type", "datasource")
    json.string("query", type)
    json.raw("hide", 0)
    json.raw("refresh", 1)
    json.end_object()


def _write_search_box(mut json: JsonWriter):
    json.begin_object()
    json.string("name", "search")
    json.string("label", "Search logs")
    json.string("type", "textbox")
    json.string("query", "")
    json.end_object()


def _write_menu(
    mut json: JsonWriter, name: StaticString, query: String, selected: String
):
    json.begin_object()
    json.string("name", name)
    json.string("label", "Job" if name == "job" else "Instance")
    json.string("type", "query")
    write_datasource(json)
    json.begin_object("query")
    json.string("query", query)
    json.string("refId", name)
    json.end_object()
    json.bool("includeAll", True)
    json.string("allValue", ".+")  # Loki rejects `.*`.
    json.bool("multi", True)
    json.raw("refresh", 2)  # When the time range changes.
    json.raw("sort", 1)
    json.begin_object("current")
    json.begin_array("text")
    json.string("", selected if selected.byte_length() > 0 else "All")
    json.end_array()
    json.begin_array("value")
    json.string("", selected if selected.byte_length() > 0 else "$__all")
    json.end_array()
    json.end_object()
    json.end_object()


def _uid(title: String) -> String:
    """Returns a stable ID of at most 40 characters, Grafana's limit."""
    var out = String("observe")
    var needs_dash = True
    for c in title.lower().as_bytes():
        var is_plain = (c >= Byte(ord("a")) and c <= Byte(ord("z"))) or (
            c >= Byte(ord("0")) and c <= Byte(ord("9"))
        )
        if not is_plain:
            needs_dash = True
            continue
        if out.byte_length() >= 38:
            break
        if needs_dash:
            out.write("-")
            needs_dash = False
        out.write(chr(Int(c)))
    return out^
