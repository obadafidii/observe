"""Dashboard panels, and how Grafana stores them."""

from .._json import JsonWriter

comptime columns = 24
"""The width of a Grafana dashboard."""

comptime _percentile_colors: List[StaticString] = [
    "#6aabf1",
    "#338ced",
    "#1b64be",
]
"""One hue from light to dark, since percentiles are ordered. Each step is
visible on both of Grafana's themes."""


enum PanelKind(Equatable, ImplicitlyCopyable):
    """How a panel shows its data."""

    case row
    """A heading over the panels below it."""
    case stat
    """One number, with its recent history behind it."""
    case time_series
    """Lines over time."""
    case logs
    """Log lines, newest first."""


@fieldwise_init
struct Query(Copyable):
    """A PromQL or LogQL query, and the name of the series it returns."""

    var expr: String
    var legend: String
    """A template such as `{{method}}`, or empty for a single series."""


struct Panel(Copyable):
    """A panel of a dashboard, before it has a position."""

    var kind: PanelKind
    var title: String
    var description: String
    var unit: String
    var queries: List[Query]
    var is_error_ratio: Bool
    """Whether to color the value by how bad it is."""
    var is_percentiles: Bool
    var has_exemplars: Bool
    """Whether to show the exemplars of the metric. Their values have to be on
    the panel's scale, so this doesn't suit a rate."""
    var is_from_loki: Bool
    var is_by_level: Bool
    """Whether the series are log levels, to stack in their usual colors."""

    def __init__(
        out self,
        kind: PanelKind,
        var title: String,
        *,
        var description: String = "",
        var unit: String = "short",
        var queries: List[Query] = [],
    ):
        self.kind = kind
        self.title = title^
        self.description = description^
        self.unit = unit^
        self.queries = queries^
        self.is_error_ratio = False
        self.is_percentiles = False
        self.has_exemplars = False
        self.is_from_loki = False
        self.is_by_level = False

    def write(self, mut json: JsonWriter, id: Int, x: Int, y: Int, w: Int):
        """Writes the panel at a position, in grid units."""
        json.begin_object()
        json.raw("id", id)
        json.string("title", self.title)
        json.begin_object("gridPos")
        json.raw("h", self.height())
        json.raw("w", w)
        json.raw("x", x)
        json.raw("y", y)
        json.end_object()
        match self.kind:
            case .row:
                json.string("type", "row")
                json.bool("collapsed", False)
                json.begin_array("panels")
                json.end_array()
            case .stat:
                json.string("type", "stat")
                self._write_data(json)
                self._write_stat_options(json)
            case .time_series:
                json.string("type", "timeseries")
                self._write_data(json)
                self._write_time_series_options(json)
            case .logs:
                json.string("type", "logs")
                self._write_data(json)
                _write_logs_options(json)
        json.end_object()

    def height(self) -> Int:
        """Returns the height in grid units."""
        match self.kind:
            case .row:
                return 1
            case .stat:
                return 5
            case .time_series:
                return 8
            case .logs:
                return 14

    def _write_data(self, mut json: JsonWriter):
        json.string("description", self.description)
        write_datasource(json, is_loki=self.is_from_loki)
        if self.is_by_level:
            json.raw("maxDataPoints", 100)  # Wide enough bars to see.
        json.begin_array("targets")
        for i in range(len(self.queries)):
            json.begin_object()
            json.string("refId", chr(ord("A") + i))
            write_datasource(json, is_loki=self.is_from_loki)
            json.string("editorMode", "code")
            json.string("expr", self.queries[i].expr)
            json.string("legendFormat", self.queries[i].legend)
            if self.is_from_loki:
                json.string("queryType", "range")
            else:
                json.bool("range", True)
                json.bool("exemplar", self.has_exemplars)
            json.end_object()
        json.end_array()

    def _write_stat_options(self, mut json: JsonWriter):
        json.begin_object("fieldConfig")
        json.begin_object("defaults")
        json.string("unit", self.unit)
        json.begin_object("color")
        if self.is_error_ratio:
            json.string("mode", "thresholds")
        else:
            json.string("mode", "fixed")
            json.string("fixedColor", "#338ced")
        json.end_object()
        json.begin_object("thresholds")
        json.string("mode", "absolute")
        json.begin_array("steps")
        _write_step(json, "green", None)
        if self.is_error_ratio:
            _write_step(json, "orange", 0.01)
            _write_step(json, "red", 0.05)
        json.end_array()
        json.end_object()
        json.end_object()
        json.begin_array("overrides")
        json.end_array()
        json.end_object()

        json.begin_object("options")
        json.string("colorMode", "value" if self.is_error_ratio else "none")
        json.string("graphMode", "area")
        json.bool("wideLayout", False)  # Keep the graph below the number.
        json.string("justifyMode", "auto")
        json.string("orientation", "auto")
        json.string("textMode", "auto")
        json.begin_object("reduceOptions")
        json.begin_array("calcs")
        json.string("", "lastNotNull")
        json.end_array()
        json.string("fields", "")
        json.bool("values", False)
        json.end_object()
        json.end_object()

    def _write_time_series_options(self, mut json: JsonWriter):
        var is_single = (
            len(self.queries) == 1 and self.queries[0].legend.byte_length() == 0
        )
        json.begin_object("fieldConfig")
        json.begin_object("defaults")
        json.string("unit", self.unit)
        json.begin_object("color")
        if is_single:
            json.string("mode", "fixed")
            json.string("fixedColor", "#338ced")
        else:
            # By name, so that filtering doesn't recolor the other series.
            json.string("mode", "palette-classic-by-name")
        json.end_object()
        json.begin_object("custom")
        if self.is_by_level:
            json.string("drawStyle", "bars")
            json.raw("lineWidth", 0)
            json.raw("fillOpacity", 80)
            json.begin_object("stacking")
            json.string("mode", "normal")
            json.string("group", "A")
            json.end_object()
        else:
            json.string("drawStyle", "line")
            json.string("lineInterpolation", "linear")
            json.raw("lineWidth", 2)
            json.raw("fillOpacity", 10 if is_single else 0)
        json.string("showPoints", "never")
        json.bool("spanNulls", False)
        json.raw("axisSoftMin", 0)  # Negative values still show.
        json.end_object()
        json.end_object()
        json.begin_array("overrides")
        if self.is_percentiles:
            var colors = materialize[_percentile_colors]()
            for i in range(len(self.queries)):
                _write_color_override(json, self.queries[i].legend, colors[i])
        if self.is_by_level:
            _write_color_override(json, "debug", "#8e8e8e")
            _write_color_override(json, "info", "#338ced")
            # Loki shortens it, unless the level is a label already.
            _write_color_override(json, "warn", "orange")
            _write_color_override(json, "warning", "orange")
            _write_color_override(json, "error", "red")
        json.end_array()
        json.end_object()

        json.begin_object("options")
        json.begin_object("legend")
        json.bool("showLegend", not is_single)
        json.string("displayMode", "list")
        json.string("placement", "bottom")
        json.begin_array("calcs")
        json.end_array()
        json.end_object()
        json.begin_object("tooltip")
        json.string("mode", "single" if is_single else "multi")
        json.string("sort", "none" if is_single else "desc")
        json.end_object()
        json.end_object()


def _write_logs_options(mut json: JsonWriter):
    json.begin_object("fieldConfig")
    json.begin_object("defaults")
    json.end_object()
    json.begin_array("overrides")
    json.end_array()
    json.end_object()
    json.begin_object("options")
    json.bool("showTime", True)
    json.bool("showLabels", False)
    json.bool("showCommonLabels", False)
    json.bool("wrapLogMessage", True)
    json.bool("prettifyLogMessage", False)
    json.bool("enableLogDetails", True)
    json.bool("showLogContextToggle", True)
    json.string("dedupStrategy", "none")
    json.string("sortOrder", "Descending")
    json.end_object()


def write_datasource(mut json: JsonWriter, *, is_loki: Bool = False):
    """Writes a reference to the data source that the dashboard's menu picks."""
    json.begin_object("datasource")
    json.string("type", "loki" if is_loki else "prometheus")
    json.string("uid", "${logs}" if is_loki else "${datasource}")
    json.end_object()


def _write_step(
    mut json: JsonWriter, color: StaticString, value: Optional[Float64]
):
    json.begin_object()
    json.string("color", color)
    if case .some(v) = value:
        json.raw("value", v)
    else:
        json.raw("value", "null")
    json.end_object()


def _write_color_override(
    mut json: JsonWriter, name: String, color: StaticString
):
    json.begin_object()
    json.begin_object("matcher")
    json.string("id", "byName")
    json.string("options", name)
    json.end_object()
    json.begin_array("properties")
    json.begin_object()
    json.string("id", "color")
    json.begin_object("value")
    json.string("mode", "fixed")
    json.string("fixedColor", color)
    json.end_object()
    json.end_object()
    json.end_array()
    json.end_object()
