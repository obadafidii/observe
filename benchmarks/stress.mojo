"""Real-time heavy-traffic stress test for `observe`.

Simulates a busy service with concurrent worker threads recording HTTP, DB,
gauge, summary, exemplar, and optional cardinality-churn metrics while live
HTTP scraper threads hit `MetricsServer` across all three exposition formats
(text 0.0.4, OpenMetrics 1.0, and Prometheus protobuf).

Run with:
    mojo build -I . benchmarks/stress.mojo -o stress.out && ./stress.out

Optional positional/flag arguments:
    --workers <n>       Worker threads generating traffic (default: 8)
    --scrapers <n>      Concurrent HTTP scraper threads (default: 2)
    --seconds <n>       Test duration in seconds (default: 10)
    --churn             Enable dynamic tenant/endpoint add+remove churn
    --slow-client       Periodically hold a half-open socket for 2s to
                        measure head-of-line blocking on `MetricsServer`
"""

from std.atomic import Atomic, Ordering
from std.experimental.net.blocking import TCPStream
from std.ffi import c_int, external_call
from std.memory import Pointer
from std.net import Ipv4Addr, SocketAddrV4
from std.sys import argv
from std.time import perf_counter_ns, sleep

from observe import (
    CounterVec,
    Gauge,
    HistogramVec,
    Label,
    MetricsServer,
    NativeHistogramVec,
    Registry,
    SummaryVec,
)

comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]
comptime _proto_accept = (
    "application/vnd.google.protobuf;"
    "proto=io.prometheus.client.MetricFamily;encoding=delimited"
)
comptime _openmetrics_accept = (
    "application/openmetrics-text;version=1.0.0;q=1.0,*/*;q=0.1"
)
comptime _text_accept = "text/plain;version=0.0.4;q=1.0"


struct Config(Copyable, ImplicitlyCopyable):
    var workers: Int
    var scrapers: Int
    var seconds: Int
    var churn: Bool
    var slow_client: Bool

    def __init__(out self):
        self.workers = 8
        self.scrapers = 2
        self.seconds = 10
        self.churn = False
        self.slow_client = False


struct WorkerStats(Copyable, ImplicitlyCopyable):
    var requests: UInt64
    var db_queries: UInt64
    var exemplars: UInt64
    var churn_ops: UInt64
    var errors: UInt64

    def __init__(out self):
        self.requests = 0
        self.db_queries = 0
        self.exemplars = 0
        self.churn_ops = 0
        self.errors = 0


struct ScrapeStats(Copyable):
    var ok_text: UInt64
    var ok_openmetrics: UInt64
    var ok_protobuf: UInt64
    var failures: UInt64
    var total_bytes: UInt64
    var latencies_ms: List[Float64]

    def __init__(out self):
        self.ok_text = 0
        self.ok_openmetrics = 0
        self.ok_protobuf = 0
        self.failures = 0
        self.total_bytes = 0
        self.latencies_ms = List[Float64]()


struct StressState(Movable):
    var config: Config
    var port: UInt16
    var registry: Registry
    var requests: CounterVec["method", "route", "status"]
    var latency: HistogramVec["method", "route"]
    var db_latency: NativeHistogramVec["query"]
    var payload_size: SummaryVec["operation"]
    var in_flight: Gauge
    var churn_counter: CounterVec["tenant", "endpoint"]
    var _stop: UInt32
    var worker_stats: List[WorkerStats]
    var scrape_stats: List[ScrapeStats]

    def __init__(
        out self, config: Config, registry: Registry, port: UInt16
    ) raises:
        self.config = config
        self.port = port
        self.registry = registry
        self.requests = CounterVec["method", "route", "status"](
            "http_requests_total",
            "HTTP requests served.",
            namespace="stress",
            registry=registry,
        )
        self.latency = HistogramVec["method", "route"](
            "http_request_duration_seconds",
            "HTTP request latency in seconds.",
            namespace="stress",
            buckets=[0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5],
            registry=registry,
        )
        self.db_latency = NativeHistogramVec["query"](
            "db_query_duration_seconds",
            "Database query latency in seconds.",
            namespace="stress",
            bucket_factor=1.1,
            max_buckets=80,
            registry=registry,
        )
        self.payload_size = SummaryVec["operation"](
            "payload_size_bytes",
            "Size of request/response payloads in bytes.",
            namespace="stress",
            registry=registry,
        )
        self.in_flight = Gauge(
            "http_requests_in_flight",
            "Requests currently executing.",
            namespace="stress",
            registry=registry,
        )
        self.churn_counter = CounterVec["tenant", "endpoint"](
            "tenant_requests_total",
            "Per-tenant dynamic cardinality counter.",
            namespace="stress",
            registry=registry,
        )
        self._stop = 0
        self.worker_stats = List[WorkerStats](
            length=config.workers, fill=WorkerStats()
        )
        self.scrape_stats = List[ScrapeStats]()
        for _ in range(config.scrapers):
            self.scrape_stats.append(ScrapeStats())

    def should_stop(self) -> Bool:
        return (
            Atomic[UInt32].load[ordering=Ordering.relaxed](
                Pointer(to=self._stop)
            )
            != 0
        )

    def request_stop(mut self):
        Atomic[UInt32].store[ordering=Ordering.relaxed](
            Pointer(to=self._stop), UInt32(1)
        )


struct ThreadArg(Copyable, ImplicitlyCopyable):
    var state: _Raw
    var index: Int

    def __init__(out self, state: _Raw, index: Int):
        self.state = state
        self.index = index


def _fast_rand(mut seed: UInt64) -> UInt64:
    # xorshift64* — lock-free per-thread PRNG for realistic skewed traffic.
    seed ^= seed >> 12
    seed ^= seed << 25
    seed ^= seed >> 27
    return seed * 2685821657736338717


def _worker_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `main()` keeps `state` and `arg` alive until all threads join.
    ref arg = raw.unsafe_bitcast[ThreadArg]()[]
    ref state = arg.state.unsafe_bitcast[StressState]()[]
    var idx = arg.index
    var seed = UInt64(0x9E37_79B9_7F4A_7C15) ^ UInt64((idx + 1) * 0xBF58_476D)

    var methods: List[String] = ["GET", "POST", "PUT", "DELETE"]
    var routes: List[String] = [
        "/api/items",
        "/api/items/:id",
        "/api/checkout",
        "/api/search",
        "/api/health",
    ]
    var queries: List[String] = ["select_item", "update_stock", "insert_order"]
    var ops: List[String] = ["read", "write"]

    # Cache the hot-path child handles for the dominant route (realistic usage).
    var hot_ok = state.requests.labels("GET", "/api/items", 200)
    var hot_hist = state.latency.labels("GET", "/api/items")

    var stats = WorkerStats()
    var step = 0
    while not state.should_stop():
        var r = _fast_rand(seed)
        state.in_flight.inc()

        # 55% cached hot-path requests, 45% dynamic label lookups.
        var use_hot = (r % 100) < 55
        var is_slow = ((r >> 8) % 100) < 3
        var latency_s = (
            Float64(((r >> 16) % 2000) + 100)
            / 1000.0 if is_slow else Float64(((r >> 16) % 25) + 1)
            / 1000.0
        )
        var attach_exemplar = (step % 250) == 0

        if use_hot:
            if attach_exemplar:
                try:
                    var tid = String(t"trace-{idx}-{step}")
                    hot_hist.observe(
                        latency_s, exemplar=[Label("trace_id", tid)]
                    )
                    hot_ok.inc(1, exemplar=[Label("trace_id", tid)])
                    stats.exemplars += 1
                except:
                    stats.errors += 1
            else:
                hot_hist.observe(latency_s)
                hot_ok.inc()
        else:
            var m = methods[Int((r >> 24) % UInt64(len(methods)))]
            var rt = routes[Int((r >> 32) % UInt64(len(routes)))]
            var bucket = (r >> 40) % 100
            var status = 500 if bucket < 2 else (404 if bucket < 7 else 200)
            var hist = state.latency.labels(m, rt)
            var ctr = state.requests.labels(m, rt, status)
            if attach_exemplar:
                try:
                    var tid = String(t"trace-{idx}-{step}")
                    hist.observe(latency_s, exemplar=[Label("trace_id", tid)])
                    ctr.inc(1, exemplar=[Label("trace_id", tid)])
                    stats.exemplars += 1
                except:
                    stats.errors += 1
            else:
                hist.observe(latency_s)
                ctr.inc()

        # Simulate DB query recorded in a NativeHistogram.
        var q = queries[Int((r >> 48) % UInt64(len(queries)))]
        var db_s = Float64(((r >> 52) % 40) + 1) / 1000.0
        state.db_latency.labels(q).observe(db_s)
        stats.db_queries += 1

        # Record payload size in SummaryVec.
        var op = ops[Int(r & 1)]
        state.payload_size.labels(op).observe(Float64(((r >> 12) % 8192) + 64))

        # Optional cardinality churn (add + remove dynamic label combinations).
        if state.config.churn and (step % 50) == 0:
            var tenant = String(t"tenant-{((r >> 4) % 200)}")
            var endpoint = String(t"/v1/res-{((r >> 18) % 10)}")
            state.churn_counter.labels(tenant, endpoint).inc()
            if (step % 100) == 0:
                _ = state.churn_counter.remove(tenant, endpoint)
            stats.churn_ops += 1

        state.in_flight.dec()
        stats.requests += 1
        step += 1

    state.worker_stats[idx] = stats
    return None


def _http_scrape(
    port: UInt16, accept: StaticString, expected_ct: StaticString
) raises -> Tuple[Int, Bool]:
    var stream = TCPStream(connect=.v4(SocketAddrV4(Ipv4Addr.localhost, port)))
    var req = String(
        "GET /metrics HTTP/1.1\r\nHost: localhost\r\nAccept: ",
        accept,
        "\r\nConnection: close\r\n\r\n",
    )
    stream.write_all(req.as_bytes())
    var out = List[Byte]()
    var buffer = List[Byte](length=8192, fill=0)
    while True:
        var n = stream.read(buffer)
        if n == 0:
            break
        out.extend(Span(buffer)[:n])

    var text = String(from_utf8_lossy=out)
    var ok = text.startswith("HTTP/1.1 200 OK\r\n") and (
        String("Content-Type: ", expected_ct) in text
    )
    if expected_ct == "application/openmetrics-text":
        ok = ok and text.endswith("# EOF\n")
    return (len(out), ok)


def _scraper_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `main()` keeps `state` and `arg` alive until all threads join.
    ref arg = raw.unsafe_bitcast[ThreadArg]()[]
    ref state = arg.state.unsafe_bitcast[StressState]()[]
    var idx = arg.index
    var round_num = 0

    while not state.should_stop():
        var mode = (round_num + idx) % 3
        var accept: StaticString
        var expected_ct: StaticString
        if mode == 0:
            accept = _text_accept
            expected_ct = "text/plain; version=0.0.4"
        elif mode == 1:
            accept = _openmetrics_accept
            expected_ct = "application/openmetrics-text"
        else:
            accept = _proto_accept
            expected_ct = "application/vnd.google.protobuf"

        var start = perf_counter_ns()
        try:
            var nbytes, ok = _http_scrape(state.port, accept, expected_ct)
            var elapsed_ms = Float64(perf_counter_ns() - start) / 1e6
            if ok:
                state.scrape_stats[idx].latencies_ms.append(elapsed_ms)
                state.scrape_stats[idx].total_bytes += UInt64(nbytes)
                if mode == 0:
                    state.scrape_stats[idx].ok_text += 1
                elif mode == 1:
                    state.scrape_stats[idx].ok_openmetrics += 1
                else:
                    state.scrape_stats[idx].ok_protobuf += 1
            else:
                state.scrape_stats[idx].failures += 1
        except:
            state.scrape_stats[idx].failures += 1

        round_num += 1
        # Keep scrapes frequent but realistic (~100ms pause per scraper).
        sleep(0.1)

    return None


def _slow_client_main(raw: _Raw) abi("C") -> Optional[_Raw]:
    # SAFETY: `main()` keeps `state` alive until all threads join.
    ref state = raw.unsafe_bitcast[StressState]()[]
    while not state.should_stop():
        try:
            # Open a connection and stall before sending headers.
            var stream = TCPStream(
                connect=.v4(SocketAddrV4(Ipv4Addr.localhost, state.port))
            )
            sleep(2.0)
            _ = stream^
        except:
            pass
        sleep(1.0)
    return None


def _percentile(sorted_vals: List[Float64], p: Float64) -> Float64:
    if len(sorted_vals) == 0:
        return 0.0
    var idx = Int(Float64(len(sorted_vals) - 1) * p)
    return sorted_vals[idx]


def _parse_args() -> Config:
    var cfg = Config()
    var args = argv()
    var i = 1
    while i < len(args):
        var flag = String(args[i])
        if flag == "--workers" and i + 1 < len(args):
            try:
                cfg.workers = max(1, Int(args[i + 1]))
            except:
                pass
            i += 2
        elif flag == "--scrapers" and i + 1 < len(args):
            try:
                cfg.scrapers = max(0, Int(args[i + 1]))
            except:
                pass
            i += 2
        elif flag == "--seconds" and i + 1 < len(args):
            try:
                cfg.seconds = max(1, Int(args[i + 1]))
            except:
                pass
            i += 2
        elif flag == "--churn":
            cfg.churn = True
            i += 1
        elif flag == "--slow-client":
            cfg.slow_client = True
            i += 1
        else:
            i += 1
    return cfg


def main() raises:
    var cfg = _parse_args()
    print(
        "observe stress test:",
        cfg.workers,
        "workers,",
        cfg.scrapers,
        "scrapers,",
        cfg.seconds,
        "s, churn=",
        cfg.churn,
        ", slow_client=",
        cfg.slow_client,
    )

    var registry = Registry()
    var server = MetricsServer(port=0, host=.localhost, registry=registry)
    var state = StressState(cfg, registry, server.port())
    # SAFETY: `state` is used again after every thread has joined.
    var state_raw = (
        Pointer(to=state)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUntrackedOrigin]()
    )

    var worker_args = List[ThreadArg](capacity=cfg.workers)
    var scraper_args = List[ThreadArg](capacity=cfg.scrapers)
    var worker_threads = List[Int](capacity=cfg.workers)
    var scraper_threads = List[Int](capacity=cfg.scrapers)

    var start_ns = perf_counter_ns()

    for i in range(cfg.workers):
        worker_args.append(ThreadArg(state_raw, i))
    for i in range(cfg.workers):
        var tid = 0
        var err = external_call["pthread_create", c_int](
            Pointer(to=tid),
            Int(0),
            _worker_main,
            Pointer(to=worker_args[i]),
        )
        if err != 0:
            raise Error(String(t"pthread_create worker {i} failed: {err}"))
        worker_threads.append(tid)

    for i in range(cfg.scrapers):
        scraper_args.append(ThreadArg(state_raw, i))
    for i in range(cfg.scrapers):
        var tid = 0
        var err = external_call["pthread_create", c_int](
            Pointer(to=tid),
            Int(0),
            _scraper_main,
            Pointer(to=scraper_args[i]),
        )
        if err != 0:
            raise Error(String(t"pthread_create scraper {i} failed: {err}"))
        scraper_threads.append(tid)

    var slow_tid = 0
    if cfg.slow_client:
        var err = external_call["pthread_create", c_int](
            Pointer(to=slow_tid), Int(0), _slow_client_main, state_raw
        )
        if err != 0:
            raise Error(String(t"pthread_create slow_client failed: {err}"))

    sleep(Float64(cfg.seconds))
    state.request_stop()

    for tid in worker_threads:
        _ = external_call["pthread_join", c_int](tid, Int(0))
    for tid in scraper_threads:
        _ = external_call["pthread_join", c_int](tid, Int(0))
    if cfg.slow_client and slow_tid != 0:
        _ = external_call["pthread_join", c_int](slow_tid, Int(0))

    var elapsed_s = Float64(perf_counter_ns() - start_ns) / 1e9
    # The threads read these through raw pointers, which keep nothing alive.
    _ = worker_args^
    _ = scraper_args^
    server^.stop()

    # Aggregate worker stats.
    var total_requests = UInt64(0)
    var total_db = UInt64(0)
    var total_exemplars = UInt64(0)
    var total_churn = UInt64(0)
    var total_worker_errors = UInt64(0)
    for ws in state.worker_stats:
        total_requests += ws.requests
        total_db += ws.db_queries
        total_exemplars += ws.exemplars
        total_churn += ws.churn_ops
        total_worker_errors += ws.errors

    # Aggregate scraper stats.
    var ok_text = UInt64(0)
    var ok_om = UInt64(0)
    var ok_pb = UInt64(0)
    var scrape_failures = UInt64(0)
    var scrape_bytes = UInt64(0)
    var all_lat = List[Float64]()
    for ss in state.scrape_stats:
        ok_text += ss.ok_text
        ok_om += ss.ok_openmetrics
        ok_pb += ss.ok_protobuf
        scrape_failures += ss.failures
        scrape_bytes += ss.total_bytes
        all_lat.extend(ss.latencies_ms.copy())
    sort(
        all_lat,
        lambda (a: Float64, b: Float64) -> Bool: a < b,
    )
    var avg_lat = Float64(0)
    for v in all_lat:
        avg_lat += v
    if len(all_lat) > 0:
        avg_lat /= Float64(len(all_lat))

    # Post-run integrity checks.
    var req_sum = Float64(0)
    var hist_count = UInt64(0)
    var db_count = UInt64(0)
    var invariants_ok = True
    var families = registry.gather()

    for family in families:
        if family.name == "stress_http_requests_total":
            for m in family.metrics:
                req_sum += m.value
        elif family.name == "stress_http_request_duration_seconds":
            for m in family.metrics:
                var last = len(m.buckets) - 1
                if m.buckets[last].count != m.count:
                    print("FAIL: classic histogram +Inf != count")
                    invariants_ok = False
                if not (m.value == m.value):
                    print("FAIL: classic histogram sum is NaN")
                    invariants_ok = False
                hist_count += m.count
        elif family.name == "stress_db_query_duration_seconds":
            for m in family.metrics:
                if case .some(n) = m.native:
                    var total = n.zero_count
                    for b in n.positive:
                        total += b.count
                    for b in n.negative:
                        total += b.count
                    if total != m.count:
                        print("FAIL: native histogram bucket sum != count")
                        invariants_ok = False
                if not (m.value == m.value):
                    print("FAIL: native histogram sum is NaN")
                    invariants_ok = False
                db_count += m.count

    var in_flight_final = state.in_flight.value()
    if req_sum != Float64(total_requests):
        print(
            "FAIL: counter mismatch: recorded=",
            req_sum,
            " expected=",
            total_requests,
        )
        invariants_ok = False
    if hist_count != total_requests:
        print(
            "FAIL: histogram count mismatch: recorded=",
            hist_count,
            " expected=",
            total_requests,
        )
        invariants_ok = False
    if db_count != total_db:
        print(
            "FAIL: native histogram count mismatch: recorded=",
            db_count,
            " expected=",
            total_db,
        )
        invariants_ok = False
    if in_flight_final != 0:
        print("FAIL: in_flight gauge != 0, got", in_flight_final)
        invariants_ok = False
    if total_worker_errors > 0:
        print("FAIL: worker errors =", total_worker_errors)
        invariants_ok = False
    if scrape_failures > 0:
        print("FAIL: scrape failures =", scrape_failures)
        invariants_ok = False

    print("\n--- Throughput ---")
    print("elapsed:         ", round(elapsed_s, 2), "s")
    print(
        "http requests:   ",
        total_requests,
        "(",
        Int(Float64(total_requests) / elapsed_s),
        "req/s )",
    )
    print(
        "db queries:      ",
        total_db,
        "(",
        Int(Float64(total_db) / elapsed_s),
        "q/s )",
    )
    print("exemplars:       ", total_exemplars)
    if cfg.churn:
        print("churn ops:       ", total_churn)

    print("\n--- Scrapes (MetricsServer) ---")
    print("ok (text):       ", ok_text)
    print("ok (openmetrics):", ok_om)
    print("ok (protobuf):   ", ok_pb)
    print("failures:        ", scrape_failures)
    print("bytes received:  ", scrape_bytes)
    if len(all_lat) > 0:
        print("latency avg:     ", round(avg_lat, 2), "ms")
        print("latency p50:     ", round(_percentile(all_lat, 0.50), 2), "ms")
        print("latency p95:     ", round(_percentile(all_lat, 0.95), 2), "ms")
        print("latency p99:     ", round(_percentile(all_lat, 0.99), 2), "ms")
        print("latency max:     ", round(all_lat[len(all_lat) - 1], 2), "ms")

    print("\n--- Integrity ---")
    if invariants_ok:
        print("PASS: all counters, histograms, gauges, and scrapes consistent")
    else:
        raise Error("stress test failed integrity checks")
