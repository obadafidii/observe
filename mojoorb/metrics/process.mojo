"""The standard `process_*` metrics."""

from std.os import listdir
from std.sys import CompilationTarget

from .._sys import (
    cpu_seconds,
    linux_sysconf,
    macos_memory,
    macos_open_files,
    macos_start_time,
    max_open_files,
)
from .family import MetricFamily, MetricType
from .registry import Collector

comptime _SC_CLK_TCK = 2
comptime _SC_PAGESIZE = 30


struct ProcessCollector(Collector, ImplicitlyCopyable):
    """Exports CPU, memory, file descriptor and start time metrics for this
    process.

    A metric that can't be read is left out.
    """

    def __init__(out self):
        """Creates a collector for the current process."""
        pass

    def describe(self) -> List[String]:
        """Returns every sample name this can produce.

        Returns:
            The names, without duplicates.
        """
        return [
            "process_cpu_seconds_total",
            "process_max_fds",
            "process_open_fds",
            "process_resident_memory_bytes",
            "process_start_time_seconds",
            "process_virtual_memory_bytes",
        ]

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            One family, with a metric for each time series.
        """
        var out = List[MetricFamily]()
        if case .some(seconds) = cpu_seconds():
            _add(
                out,
                "process_cpu_seconds_total",
                "Total user and system CPU time spent in seconds.",
                .counter,
                seconds,
            )
        if case .some(limit) = max_open_files():
            _add(
                out,
                "process_max_fds",
                "Maximum number of open file descriptors.",
                .gauge,
                limit,
            )
        comptime if CompilationTarget.is_linux():
            try:
                # One of the entries is the descriptor that lists them.
                _add_open_files(out, Float64(len(listdir("/proc/self/fd")) - 1))
            except:
                pass
            try:
                _collect_stat(out)
            except:
                pass
        elif CompilationTarget.is_macos():
            if case .some(count) = macos_open_files():
                _add_open_files(out, count)
            if case .some((virtual, resident)) = macos_memory():
                _add_memory(out, virtual=virtual, resident=resident)
            if case .some(time) = macos_start_time():
                _add_start_time(out, time)
        return out^


def _add(
    mut out: List[MetricFamily],
    name: String,
    help: String,
    type: MetricType,
    value: Float64,
):
    var family = MetricFamily(name, help, type)
    family.add(value)
    out.append(family^)


def _add_open_files(mut out: List[MetricFamily], count: Float64):
    _add(
        out,
        "process_open_fds",
        "Number of open file descriptors.",
        .gauge,
        count,
    )


def _add_memory(
    mut out: List[MetricFamily], *, virtual: Float64, resident: Float64
):
    _add(
        out,
        "process_virtual_memory_bytes",
        "Virtual memory size in bytes.",
        .gauge,
        virtual,
    )
    _add(
        out,
        "process_resident_memory_bytes",
        "Resident memory size in bytes.",
        .gauge,
        resident,
    )


def _add_start_time(mut out: List[MetricFamily], time: Float64):
    _add(
        out,
        "process_start_time_seconds",
        "Start time of the process since unix epoch in seconds.",
        .gauge,
        time,
    )


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _collect_stat(mut out: List[MetricFamily]) raises:
    var stat = _read("/proc/self/stat")
    # The second field is the command in parentheses, which can itself hold
    # spaces and parentheses, so count fields from the last ")".
    guard case .some(end) = stat.rfind(")") else:
        return
    var fields = List[String]()
    for field in stat[byte = end + 1 :].split():
        fields.append(String(field))
    # fields[0] is field 3 in proc_pid_stat(5).
    var start_ticks = Float64(Int(fields[22 - 3]))
    _add_memory(
        out,
        virtual=Float64(Int(fields[23 - 3])),
        resident=Float64(Int(fields[24 - 3]) * linux_sysconf(_SC_PAGESIZE)),
    )
    for line in _read("/proc/stat").splitlines():
        if line.startswith("btime "):
            var boot = Float64(Int(line[byte=6:]))
            _add_start_time(
                out, boot + start_ticks / Float64(linux_sysconf(_SC_CLK_TCK))
            )
            break
