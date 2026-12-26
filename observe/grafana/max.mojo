"""A dashboard and alerts for MAX, Modular's server for AI models.

MAX and the GPU exporters have renamed their metrics, so each query accepts
the old names too.
"""

from ._layout import Menu, Section, job_menus
from ._panel import Panel, Query
from ._queries import Scope
from ._rule import Rule
from .alerts import AlertRules
from .dashboard import Dashboard

comptime _filter = 'job=~"$job",instance=~"$instance"'
comptime _gpus = 'instance=~"$gpu_host"'

comptime _nvidia_legend = "{{Hostname}} GPU {{gpu}}"
comptime _amd_legend = "{{hostname}} GPU {{gpu_id}}"


def max_dashboard(*, title: String = "MAX", job: String = "") -> Dashboard:
    """Returns a dashboard for `max serve`, and for the GPUs it runs on.

    It shows how fast answers start and continue, tokens per second, errors,
    how many requests run and wait, batches, the KV cache, and the GPUs. MAX
    serves these metrics on port 8001, and Prometheus has to scrape them. The
    GPU panels need NVIDIA's DCGM exporter or AMD's Device Metrics Exporter.

    ```mojo
    max_dashboard(job="max").save("max.json")
    ```

    This is also ready to use, without Mojo, in the folder
    [max](https://github.com/obadafidii/observe/tree/main/max).

    Args:
        title: The dashboard's title.
        job: The Prometheus job to show at first, or empty for all.

    Returns:
        The dashboard. Add panels for your own metrics with `add_panel()`.
    """
    # Every server has this one from the start.
    var menus = job_menus('__name__=~"max(serve)?_pipeline_load_total"', job)
    menus.append(
        Menu(
            "gpu_host",
            "GPU host",
            (
                'label_values({__name__=~"DCGM_FI_DEV_GPU_UTIL(_RATIO)?|'
                'gpu_gfx_activity"}, instance)'
            ),
            "",
        )
    )
    return Dashboard(
        _title=title,
        _menus=menus^,
        _sections=[
            Section("Overview", _overview()),
            Section("Speed", _speed()),
            Section("Traffic", _traffic()),
            Section("GPUs", _gpu_panels()),
        ],
        _last_sections=[
            Section("Batches and KV cache, from max serve --legacy", _engine())
        ],
    )


def max_alerts(*, job: String, first_token: Float64 = 0) -> AlertRules:
    """Returns alerts for `max serve`.

    - An instance is down, or the whole job is missing.
    - More than 5% of the requests fail with a 5xx status.
    - Requests lose their place in the KV cache for lack of room, which wastes
      work. This one needs `max serve --legacy`.
    - The first token takes too long, if you set a limit.

    ```mojo
    max_alerts(job="max", first_token=2).save("max.rules.yml")
    ```

    Args:
        job: The name of MAX's job in Prometheus.
        first_token: The most seconds that 95% of the answers may take to
            start, or 0 for no such alert.

    Returns:
        The rules.
    """
    var alerts = AlertRules(job=job, registry=.none)
    var filter = String(t'job="{job}"')
    var scope = Scope(filter, "5m")
    alerts._rules.append(
        Rule(
            "MaxRequestsFailing",
            _error_ratio(scope) + " > 0.05",
            "10m",
            .critical,
            "{{ $value | humanizePercentage }} of the requests to MAX fail",
        )
    )
    alerts._rules.append(
        Rule(
            "MaxKvCacheFull",
            _total_rate("cache_preemption_count_total", scope) + " > 0",
            "10m",
            .warning,
            (
                "MAX stops requests to make room in its KV cache. Send fewer"
                " at a time, or give the cache more memory"
            ),
        )
    )
    if first_token > 0:
        var millis = first_token * 1000
        var slowest = _quantile("time_to_first_token_milliseconds", 0.95, scope)
        alerts._rules.append(
            Rule(
                "MaxFirstTokenSlow",
                String(t"{slowest} > {millis}"),
                "10m",
                .warning,
                String(
                    t"5% of the answers from MAX take more than {first_token} s"
                    t" to start"
                ),
            )
        )
    return alerts^


def _scope() -> Scope:
    return Scope(_filter, "$__rate_interval")


def _either(name: String, scope: Scope, extra: String = "") -> String:
    """Returns the series of a metric, which MAX 26.8 renamed."""
    var new = scope.select("max_" + name, extra)
    var old = scope.select("maxserve_" + name, extra)
    return String(t"{new} or {old}")


def _rate(name: String, scope: Scope, extra: String = "") -> String:
    var new = scope.select("max_" + name, extra)
    var old = scope.select("maxserve_" + name, extra)
    return String(t"rate({new}[{scope.window}]) or rate({old}[{scope.window}])")


def _total_rate(
    name: String, scope: Scope, *, by: String = "", extra: String = ""
) -> String:
    var split = String(t" by ({by}) ") if by.byte_length() > 0 else ""
    return String(t"sum{split}({_rate(name, scope, extra)})")


def _error_ratio(scope: Scope) -> String:
    """Returns the share of requests with a 5xx status. It's 0 and not absent
    when none failed."""
    var errors = _total_rate("request_count_total", scope, extra='code=~"5.."')
    var all = _total_rate("request_count_total", scope)
    return String(t"({errors} or vector(0)) / {all}")


def _quantile(
    name: String, q: Float64, scope: Scope, by: String = ""
) -> String:
    var labels = String(by, ", le") if by.byte_length() > 0 else "le"
    var buckets = _total_rate(name + "_bucket", scope, by=labels)
    return String(t"histogram_quantile({q}, {buckets})")


def _stat(
    title: String, expr: String, *, unit: String = "short", help: String
) -> Panel:
    return Panel(
        .stat, title, description=help, unit=unit, queries=[Query(expr, "")]
    )


def _overview() -> List[Panel]:
    var errors = _stat(
        "Error rate",
        _error_ratio(_scope()),
        unit="percentunit",
        help="The share of requests that failed with a 5xx status.",
    )
    errors.is_error_ratio = True
    return [
        _stat(
            "Servers up",
            String(t"sum({_scope().select('up')})"),
            help="How many MAX servers Prometheus can scrape.",
        ),
        _stat(
            "Requests",
            _total_rate("request_count_total", _scope()),
            unit="reqps",
            help="API requests, without health checks.",
        ),
        errors^,
        _stat(
            "First token, p95",
            _quantile("time_to_first_token_milliseconds", 0.95, _scope()),
            unit="ms",
            help="95% of the answers start within this time.",
        ),
        _stat(
            "Between tokens, p95",
            _quantile("itl_milliseconds", 0.95, _scope()),
            unit="ms",
            help="95% of the waits between two tokens are at most this long.",
        ),
        _stat(
            "Output tokens per second",
            _total_rate("num_output_tokens_total", _scope()),
            help="Tokens written, by all servers together.",
        ),
    ]


def _percentiles(
    title: String, name: String, *, unit: String, help: String
) -> Panel:
    var out = Panel(
        .time_series,
        title,
        description=help,
        unit=unit,
        queries=[
            Query(_quantile(name, 0.5, _scope()), "p50"),
            Query(_quantile(name, 0.95, _scope()), "p95"),
            Query(_quantile(name, 0.99, _scope()), "p99"),
        ],
    )
    out.is_percentiles = True
    return out^


def _lines(
    title: String,
    var queries: List[Query],
    *,
    unit: String = "short",
    help: String,
) -> Panel:
    return Panel(
        .time_series, title, description=help, unit=unit, queries=queries^
    )


def _speed() -> List[Panel]:
    return [
        _percentiles(
            "Time to first token",
            "time_to_first_token_milliseconds",
            unit="ms",
            help=(
                "From receiving a request to the first token of the answer,"
                " with the time it waits."
            ),
        ),
        _percentiles(
            "Time between tokens",
            "itl_milliseconds",
            unit="ms",
            help="How long each token takes after the one before it.",
        ),
        _percentiles(
            "Whole requests",
            "request_time_milliseconds",
            unit="ms",
            help="From receiving a request to the end of the answer.",
        ),
        _lines(
            "Time to first token, p95 by prompt length",
            [
                Query(
                    _quantile(
                        "time_to_first_token_by_prompt_length_milliseconds",
                        0.95,
                        _scope(),
                        "prompt_length",
                    ),
                    "{{prompt_length}}",
                )
            ],
            unit="ms",
            help="Long prompts take longer to read. Needs MAX 26.8 or newer.",
        ),
    ]


def _traffic() -> List[Panel]:
    return [
        _lines(
            "Requests by status",
            [
                Query(
                    _total_rate("request_count_total", _scope(), by="code"),
                    "{{code}}",
                )
            ],
            unit="reqps",
            help="499 means that the client left before the answer.",
        ),
        _lines(
            "Tokens per second",
            [
                Query(_total_rate("num_input_tokens_total", _scope()), "input"),
                Query(
                    _total_rate("num_output_tokens_total", _scope()), "output"
                ),
            ],
            help="Tokens read in prompts, and tokens written in answers.",
        ),
        _lines(
            "Requests running and waiting",
            [
                Query(
                    String(t"sum({_either('num_requests_running', _scope())})"),
                    "running",
                ),
                Query(
                    String(t"sum({_either('num_requests_queued', _scope())})"),
                    "waiting",
                ),
            ],
            help=(
                "If more and more wait, the server can't keep up. Only max"
                " serve --legacy reports those that wait."
            ),
        ),
        _lines(
            "Tokens per request, p95",
            [
                Query(
                    _quantile(
                        "input_tokens_per_request_tokens", 0.95, _scope()
                    ),
                    "input",
                ),
                Query(
                    _quantile(
                        "output_tokens_per_request_tokens", 0.95, _scope()
                    ),
                    "output",
                ),
            ],
            help="95% of the prompts and answers are at most this long.",
        ),
    ]


def _engine() -> List[Panel]:
    var used = _either("cache_num_used_blocks", _scope())
    var total = _either("cache_num_total_blocks", _scope())
    var hits = _total_rate("cache_hits_tokens_total", _scope())
    var misses = _total_rate("cache_misses_tokens_total", _scope())
    var phase = "{{batch_type}}"
    return [
        _lines(
            "KV cache in use",
            [
                Query(
                    String(
                        t"sum by (instance) ({used}) /"
                        t" sum by (instance) ({total})"
                    ),
                    "{{instance}}",
                )
            ],
            unit="percentunit",
            help="When it's full, requests wait or start again.",
        ),
        _lines(
            "Prompt tokens found in the cache",
            [Query(String(t"{hits} / ({hits} + {misses})"), "")],
            unit="percentunit",
            help="The share of prompt tokens that needed no work again.",
        ),
        _lines(
            "Batch size, p50",
            [
                Query(
                    _quantile("batch_size", 0.5, _scope(), "batch_type"), phase
                )
            ],
            help="Requests per batch. CE reads prompts, and TG writes tokens.",
        ),
        _lines(
            "Batch time, p95",
            [
                Query(
                    _quantile(
                        "batch_execution_time_milliseconds",
                        0.95,
                        _scope(),
                        "batch_type",
                    ),
                    phase,
                )
            ],
            unit="ms",
            help=(
                "How long a batch runs. CE reads prompts, and TG writes tokens."
            ),
        ),
    ]


def _gpu_panels() -> List[Panel]:
    var gpus = Scope(_gpus, "")

    def nvidia(name: String) {gpus} -> String:
        return gpus.select("DCGM_FI_DEV_" + name)

    def amd(name: String) {gpus} -> String:
        return gpus.select("gpu_" + name)

    var used = nvidia("FB_USED")
    var used_bytes = nvidia("FB_USED_BYTES")
    return [
        _gpu_panel(
            "GPU busy",
            String(t"{nvidia('GPU_UTIL')} / 100 or {nvidia('GPU_UTIL_RATIO')}"),
            String(t"{amd('gfx_activity')} / 100"),
            unit="percentunit",
            help=(
                "The share of the time that the GPU does anything. MAX can be"
                " slow with a busy GPU, so look at the tokens per second too."
            ),
        ),
        _gpu_panel(
            "GPU memory in use",
            String(
                t"{used} / ({used} + {nvidia('FB_FREE')}) or {used_bytes} /"
                t" ({used_bytes} + {nvidia('FB_FREE_BYTES')})"
            ),
            String(t"{amd('used_vram')} / {amd('total_vram')}"),
            unit="percentunit",
            help="MAX reserves most of it at the start, for the KV cache.",
        ),
        _gpu_panel(
            "GPU power",
            String(t"{nvidia('POWER_USAGE')} or {nvidia('BOARD_POWER_WATTS')}"),
            String(t"{amd('package_power')} or {amd('average_package_power')}"),
            unit="watt",
            help="What each GPU draws.",
        ),
        _gpu_panel(
            "GPU temperature",
            String(t"{nvidia('GPU_TEMP')} or {nvidia('GPU_TEMP_CELSIUS')}"),
            String(
                t"{amd('junction_temperature')} or {amd('edge_temperature')}"
            ),
            unit="celsius",
            help="A GPU that gets too hot slows itself down.",
        ),
    ]


def _gpu_panel(
    title: String, nvidia: String, amd: String, *, unit: String, help: String
) -> Panel:
    return _lines(
        title,
        [Query(nvidia, _nvidia_legend), Query(amd, _amd_legend)],
        unit=unit,
        help=help,
    )
