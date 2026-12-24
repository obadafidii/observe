"""Writes the pages in this folder from the docstrings in the code.

    python docs/generate.py          writes them
    python docs/generate.py --check  fails if they're out of date

Each page is the docstring of a package, followed by a reference for the names
listed in PAGES. A name that `observe` exports must be on a page or in
LEFT_OUT, so that a new one can't be forgotten.
"""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# File name, title, package, and what its reference shows, most used first.
PAGES = [
    (
        "metrics.md",
        "Metrics",
        "metrics",
        """Counter Gauge Histogram NativeHistogram Summary GaugeFunc MetricVec
        linear_buckets exponential_buckets default_buckets Label MetricsServer
        MetricsSender Pusher Registry default_registry Format Collector MetricFamily
        MetricError MetricErrorKind PushError PushErrorKind OtlpError
        OtlpErrorKind""",
    ),
    (
        "dashboards.md",
        "Dashboards and alerts",
        "grafana",
        """Dashboard AlertRules max_dashboard max_alerts AlertError AlertErrorKind FileError
        FileErrorKind""",
    ),
    ("logs.md", "Logs", "logs", "Logger LogLevel LogStream FieldValue"),
    (
        "traces.md",
        "Traces",
        "traces",
        "Tracer Span SpanKind TraceContext TraceError TraceErrorKind",
    ),
]

# What most users never name: the results of methods, and parts for those who
# write their own collectors or metric types. The docstrings still cover them.
LEFT_OUT = """Bucket ExceptionCounter Exemplar InProgress Instrument Metric
MetricType NativeBucket NativeBuckets Observer ProcessCollector RegistryChoice
Timer encode_openmetrics encode_protobuf encode_text""".split()

# Methods that work behind the scenes, or that few need. A dot limits one to
# its type.
HIDDEN = {
    "__deinit__",
    "__enter__",
    "__exit__",
    "collect",
    "describe",
    "write_to",
    "Counter.value",
    "Gauge.observe",
    "Gauge.value",
    "Histogram.count",
    "Histogram.sum",
    "MetricVec.__init__",
    "MetricVec.labels_from",
    "NativeHistogram.count",
    "NativeHistogram.sum",
    "PushError.__init__",
    "Registry.names",
    "Summary.count",
    "Summary.sum",
}


def load():
    """Returns the packages by name, and every public name's documentation."""
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "docs.json"
        subprocess.run(
            ["mojo", "doc", "-o", str(path), "observe"], cwd=ROOT, check=True
        )
        root = json.loads(path.read_text())["decl"]
    names = {}

    def visit(node):
        for kind in ("structs", "traits", "functions", "aliases"):
            for item in node.get(kind, []):
                names[item["name"]] = item
        for kind in ("packages", "modules"):
            for child in node.get(kind, []):
                visit(child)

    visit(root)
    return {p["name"]: p for p in root["packages"]}, names


def exports():
    """Returns the names that `observe` exports."""
    source = (ROOT / "observe/__init__.mojo").read_text()
    found = []
    for names in re.findall(r"^from \S+ import (\([^)]*\)|.+)", source, re.M):
        found += re.findall(r"\w+", names)
    return found


def text(*parts):
    """Joins paragraphs, without the indentation that args keep."""
    return "\n\n".join(p.strip() for p in parts if p.strip())


def signature(overload, name):
    """Returns how to call a function."""
    out = overload["signature"]
    out = re.sub(r"^def ", "", out)
    out = re.sub(r"^__init__", name, out)
    out = re.sub(r"\((?:out |mut |deinit |var |ref )?self(?:, )?", "(", out)
    out = re.sub(r" where .*$", "", out)
    # `SpanKind = SpanKind.server` is `SpanKind = .server` in code.
    out = re.sub(r"\b(\w+) = \1\.", r"\1 = .", out)
    out = re.sub(r"= Dict\(List\(.*NoneType\(None\)\)", "= {}", out)
    out = re.sub(r'Float64\("([^"]*)"\)', r"\1", out)
    if len(out) <= 80:
        return out
    # One argument per line, without breaking inside brackets.
    start = out.index("(", out.index("]") if "[" in out.split("(")[0] else 0)
    depth, args, current = 0, [], ""
    for i in range(start, len(out)):
        c = out[i]
        if c in "([{":
            depth += 1
            if depth == 1:
                continue
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                break
        if c == "," and depth == 1:
            args.append(current.strip())
            current = ""
        else:
            current += c
    args.append(current.strip())
    lines = "".join(f"    {arg},\n" for arg in args)
    return f"{out[:start]}(\n{lines}){out[i + 1:]}"


def write_function(function, name, level):
    out = []
    heading = f"`{name}()`"
    out.append(f"{'#' * level} {heading}")
    for overload in function["overloads"]:
        out.append(f"```mojo\n{signature(overload, name)}\n```")
        out.append(text(overload["summary"], overload["description"]))
        rows = []
        for arg in overload.get("parameters", []) + overload["args"]:
            if arg.get("description"):
                about = " ".join(arg["description"].split())
                rows.append(f"- `{arg['name']}`: {about}")
        if rows:
            out.append("\n".join(rows))
        returns = (overload.get("returns") or {}).get("doc", "")
        if returns and not overload["summary"].startswith("Returns"):
            returns = returns.strip()
            out.append(f"**Returns:** {returns[0].lower()}{returns[1:]}")
        if overload.get("raisesDoc"):
            raises = overload["raisesDoc"].strip()
            out.append(f"**Raises:** {raises[0].lower()}{raises[1:]}")
    return [part for part in out if part]


def write_type(item, vectors):
    name = item["name"]
    out = [f"### `{name}`", text(item["summary"], item["description"])]
    if name == "MetricVec":
        rows = [f"- `{v['name']}`: {v['summary']}" for v in vectors]
        out.append(
            "Each of these takes the same arguments as the type that it"
            " splits, such as `buckets=` for a `HistogramVec`:"
        )
        out.append("\n".join(rows))
    cases = [a for a in item.get("aliases", []) if "__enum_init" in a["value"]]
    if cases:
        rows = [f"- `.{a['name']}`: {text(a['summary'])}" for a in cases]
        out.append("\n".join(rows))
    if item.get("fields"):
        rows = [f"- `{f['name']}`: {f['summary']}" for f in item["fields"]]
        out.append("Fields:")
        out.append("\n".join(rows))
    for function in item.get("functions", []):
        method = function["name"]
        if f"{name}.{method}" in HIDDEN:
            continue
        # A collector is the one type whose hidden methods users write.
        if method in HIDDEN and name != "Collector":
            continue
        if name == "FieldValue":
            continue  # It's only ever converted to.
        shown = name if method == "__init__" else method
        out += write_function(function, shown, 4)
    return [part for part in out if part]


def write_page(title, package, names, listed):
    # "Traces: where the time went" under the title "Traces".
    summary = package["summary"].split(": ", 1)[-1]
    out = [
        f"# {title}",
        text(summary[0].upper() + summary[1:], package["description"]),
        "## Reference",
    ]
    vectors = [i for n, i in names.items() if n.endswith("Vec") and "value" in i]
    for name in listed:
        item = names[name]
        if item["kind"] == "function":
            out += write_function(item, name, 3)
        else:
            out += write_type(item, vectors)
    out.append(
        "---\n\nGenerated from the code by [generate.py](generate.py). To"
        " change this page, change the docstrings and run it again."
    )
    return "\n\n".join(out) + "\n"


def main():
    only_check = sys.argv[1:] == ["--check"]
    packages, names = load()
    covered = set(LEFT_OUT)
    for _, _, _, listed in PAGES:
        covered.update(listed.split())
    if "MetricVec" in covered:
        covered.update(n for n in names if n.endswith("Vec"))
    missing = [name for name in exports() if name not in covered]
    if missing:
        sys.exit(
            f"docs/generate.py: add {', '.join(missing)} to a page in PAGES,"
            " or to LEFT_OUT"
        )

    stale = []
    for file, title, package, listed in PAGES:
        page = write_page(title, packages[package], names, listed.split())
        path = ROOT / "docs" / file
        if only_check:
            if not path.exists() or path.read_text() != page:
                stale.append(f"docs/{file}")
        else:
            path.write_text(page)
    if stale:
        sys.exit(f"{', '.join(stale)}: out of date, run docs/generate.py")


if __name__ == "__main__":
    main()
