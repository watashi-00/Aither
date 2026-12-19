#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Capacity characterization benchmark for the Aither Runtime.

Issue #186 characterized the worker pool up to 8 workers; issue #105
adds worker scale to the configured cap, long slow streams, owner-thread
polling CPU, and idle/busy worker-pool RSS, to decide whether
multiplexed provider I/O is justified over a larger bounded pool.

Measures what the resident-capacity benchmark does not: process RSS,
latency percentiles, throughput, native worker-pool saturation, overload
backpressure, recovery, and cancellation cost.

Two provider paths, both deterministic and offline:

* Synchronous mixed load (chat, streaming, host-tool loop, retrieval) runs
  against the in-process fake providers. No network, no model latency.
* Worker-pool load runs the real scheduler and native worker pool through
  the Ollama adapter against a controlled loopback HTTP server in this
  process. The fake chat provider does not support the worker transport,
  so it cannot exercise the pool; the loopback server holds provider
  latency constant while real sockets, HTTP parsing, queueing, and
  cancellation are measured. It does not measure model inference.

Each scenario runs in its own Lua child process. The child emits JSON
lines; phase lines are barriers where this orchestrator samples steady
process RSS before releasing the child. Peak RSS is sampled concurrently.

Usage from the repository root, after building the native runtime
(build/native) and Lua 5.5 (native/.deps/lua-5.5.1 or `lua` on PATH):

    python3 benchmarks/aither/capacity/capacity_benchmark.py
    python3 benchmarks/aither/capacity/capacity_benchmark.py --profile quick

Results land in benchmarks/results/capacity/<run-id>/ as results.json,
environment.json, and report.md. There are no pass/fail thresholds: this
is a measurement harness, not a CI gate. Numbers describe the machine
recorded in environment.json, not a supported capacity guarantee.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WORKLOAD = Path(__file__).resolve().parent / "capacity_workload.lua"

BENCH_DIRECTIVE = re.compile(
    r"bench delay_ms=(\d+) chunks=(\d+) chunk_interval_ms=(\d+)"
)


def parse_bench_directive(content: str) -> tuple[int, int, int]:
    """Extract (delay_ms, chunks, chunk_interval_ms) from a user message."""
    match = BENCH_DIRECTIVE.search(content or "")
    if not match:
        return 0, 1, 0
    delay_ms, chunks, interval_ms = (int(group) for group in match.groups())
    return delay_ms, max(chunks, 1), interval_ms


def median(values: list[float]) -> float:
    return statistics.median(values) if values else 0.0


def parse_vmrss_bytes(status_text: str) -> int | None:
    for line in status_text.splitlines():
        if line.startswith("VmRSS:"):
            parts = line.split()
            if len(parts) >= 2:
                return int(parts[1]) * 1024
    return None


def parse_process_status(status_text: str) -> dict:
    """VmRSS/VmSize in bytes and thread count from /proc/<pid>/status."""
    parsed: dict = {}
    for line in status_text.splitlines():
        key, _, rest = line.partition(":")
        parts = rest.split()
        if not parts:
            continue
        if key in ("VmRSS", "VmSize"):
            parsed[key.lower() + "_bytes"] = int(parts[0]) * 1024
        elif key == "Threads":
            parsed["threads"] = int(parts[0])
    return parsed


def process_status(pid: int) -> dict:
    if sys.platform.startswith("linux"):
        try:
            return parse_process_status(
                Path(f"/proc/{pid}/status").read_text(encoding="utf-8")
            )
        except OSError:
            return {}
    rss = process_rss_bytes(pid)
    return {"vmrss_bytes": rss} if rss else {}


def process_rss_bytes(pid: int) -> int | None:
    """Current resident set size of a process, or None if unavailable."""
    if sys.platform.startswith("linux"):
        try:
            return parse_vmrss_bytes(
                Path(f"/proc/{pid}/status").read_text(encoding="utf-8")
            )
        except OSError:
            return None
    if sys.platform == "win32":
        return _windows_rss_bytes(pid)
    return None


def _windows_rss_bytes(pid: int) -> int | None:
    import ctypes
    from ctypes import wintypes

    class ProcessMemoryCounters(ctypes.Structure):
        _fields_ = [
            ("cb", wintypes.DWORD),
            ("PageFaultCount", wintypes.DWORD),
            ("PeakWorkingSetSize", ctypes.c_size_t),
            ("WorkingSetSize", ctypes.c_size_t),
            ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
            ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
            ("PagefileUsage", ctypes.c_size_t),
            ("PeakPagefileUsage", ctypes.c_size_t),
        ]

    process_query_limited = 0x1000
    kernel32 = ctypes.windll.kernel32
    psapi = ctypes.windll.psapi
    handle = kernel32.OpenProcess(process_query_limited, False, pid)
    if not handle:
        return None
    try:
        counters = ProcessMemoryCounters()
        counters.cb = ctypes.sizeof(counters)
        if not psapi.GetProcessMemoryInfo(
            handle, ctypes.byref(counters), counters.cb
        ):
            return None
        return int(counters.WorkingSetSize)
    finally:
        kernel32.CloseHandle(handle)


class ControlledProviderServer(ThreadingHTTPServer):
    """Loopback Ollama-shaped streaming server with deterministic delays.

    The delay, chunk count, and chunk interval come from the benchmark
    directive in the last user message, so one server serves every
    scenario. Sleeping handler threads model provider latency; the server
    process is the orchestrator, so its memory is not in the child RSS.
    """

    daemon_threads = True
    allow_reuse_address = True
    # socketserver's default listen backlog is 5. Past a handful of
    # simultaneous connects the kernel drops SYNs and clients wait out
    # TCP retransmission backoff (1 s, 2 s, ...), which would measure
    # the harness server instead of the worker pool. The backlog must
    # cover the largest worker count in the matrix.
    request_queue_size = 1024

    def __init__(self, address):
        super().__init__(address, _ControlledProviderHandler)
        self.lock = threading.Lock()
        self.active_requests = 0
        self.peak_active_requests = 0
        self.total_requests = 0


class _ControlledProviderHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, _format, *_args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        request = json.loads(self.rfile.read(length) or b"{}")
        messages = request.get("messages", [])
        user_content = next(
            (
                message.get("content", "")
                for message in reversed(messages)
                if message.get("role") == "user"
                and isinstance(message.get("content"), str)
            ),
            "",
        )
        delay_ms, chunks, interval_ms = parse_bench_directive(user_content)
        with self.server.lock:
            self.server.active_requests += 1
            self.server.total_requests += 1
            self.server.peak_active_requests = max(
                self.server.peak_active_requests,
                self.server.active_requests,
            )
        try:
            if delay_ms:
                time.sleep(delay_ms / 1000)
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            for index in range(chunks):
                if index and interval_ms:
                    time.sleep(interval_ms / 1000)
                self._write_row("token ", done=False)
            self._write_row("", done=True)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass
        finally:
            with self.server.lock:
                self.server.active_requests -= 1

    def _write_row(self, content: str, done: bool):
        row = {
            "model": "capacity-benchmark-model",
            "message": {"role": "assistant", "content": content},
            "done": done,
        }
        if done:
            row["done_reason"] = "stop"
        chunk = json.dumps(row, separators=(",", ":")).encode() + b"\n"
        frame = f"{len(chunk):X}\r\n".encode() + chunk + b"\r\n"
        self.wfile.write(frame)
        self.wfile.flush()


class RssSampler(threading.Thread):
    """Samples child RSS until stopped; keeps the peak."""

    def __init__(self, pid: int, interval_seconds: float = 0.005):
        super().__init__(daemon=True)
        self.pid = pid
        self.interval_seconds = interval_seconds
        self.peak_rss_bytes = 0
        self.samples = 0
        self._stop_event = threading.Event()

    def run(self):
        while not self._stop_event.is_set():
            rss = process_rss_bytes(self.pid)
            if rss:
                self.samples += 1
                self.peak_rss_bytes = max(self.peak_rss_bytes, rss)
            self._stop_event.wait(self.interval_seconds)

    def stop(self) -> dict:
        self._stop_event.set()
        self.join(timeout=2)
        return {
            "peak_rss_bytes": self.peak_rss_bytes or None,
            "rss_samples": self.samples,
        }


def find_lua(explicit: str | None) -> str:
    candidates = [
        explicit,
        os.environ.get("AITHER_LUA"),
        str(ROOT / "native" / ".deps" / "lua-5.5.1" / "lua"),
        str(ROOT / "native" / ".deps" / "lua-5.5.1" / "lua.exe"),
        shutil.which("lua"),
        shutil.which("lua5.5"),
    ]
    for candidate in candidates:
        if candidate and Path(candidate).exists():
            return candidate
        if candidate and shutil.which(candidate):
            return candidate
    raise SystemExit(
        "Lua 5.5 not found. Build it with native/scripts/setup_lua_linux.sh "
        "(or the Windows equivalent), put `lua` on PATH, or pass --lua."
    )


def child_environment(native_dir: Path, lua: str) -> dict:
    environment = os.environ.copy()
    environment["LUA_PATH"] = (
        f"{ROOT / 'src' / '?.lua'};{ROOT / 'src' / '?' / 'init.lua'};;"
    )
    extension = "dll" if sys.platform == "win32" else "so"
    environment["LUA_CPATH"] = f"{native_dir / 'lua' / f'?.{extension}'};;"
    # The native modules link liblua; its directory may be outside the
    # repository when --lua points at an external build.
    library_path = [str(native_dir), str(Path(lua).resolve().parent)]
    lua_deps = ROOT / "native" / ".deps" / "lua-5.5.1"
    if lua_deps.exists():
        library_path.append(str(lua_deps))
    existing = environment.get("LD_LIBRARY_PATH")
    if existing:
        library_path.append(existing)
    environment["LD_LIBRARY_PATH"] = os.pathsep.join(library_path)
    environment["PATH"] = str(native_dir) + os.pathsep + environment.get(
        "PATH", ""
    )
    return environment


def run_scenario(
    lua: str,
    native_dir: Path,
    arguments: list[str],
    timeout_seconds: int = 240,
) -> dict:
    """Run one workload scenario; return its result plus RSS observations."""
    process = subprocess.Popen(
        [lua, str(WORKLOAD), *arguments],
        cwd=ROOT,
        env=child_environment(native_dir, lua),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    sampler = RssSampler(process.pid)
    sampler.start()
    phases = []
    result = None
    stderr_lines: list[str] = []

    def drain_stderr():
        assert process.stderr is not None
        for line in process.stderr:
            stderr_lines.append(line.rstrip())

    stderr_thread = threading.Thread(target=drain_stderr, daemon=True)
    stderr_thread.start()
    deadline = time.monotonic() + timeout_seconds
    try:
        assert process.stdout is not None and process.stdin is not None
        for line in process.stdout:
            if time.monotonic() > deadline:
                process.kill()
                raise SystemExit(
                    f"scenario timed out after {timeout_seconds}s: "
                    f"{' '.join(arguments)}"
                )
            line = line.strip()
            if not line:
                continue
            payload = json.loads(line)
            if payload.get("event") == "phase":
                # The child is blocked at the barrier; sample steady RSS.
                samples = []
                status = {}
                for _ in range(5):
                    status = process_status(process.pid)
                    if status.get("vmrss_bytes"):
                        samples.append(status["vmrss_bytes"])
                    time.sleep(0.01)
                payload["rss_bytes"] = (
                    int(statistics.median(samples)) if samples else None
                )
                payload["vmsize_bytes"] = status.get("vmsize_bytes")
                payload["threads"] = status.get("threads")
                phases.append(payload)
                process.stdin.write("\n")
                process.stdin.flush()
            elif payload.get("event") == "result":
                result = payload
        process.stdin.close()
        return_code = process.wait(timeout=30)
    finally:
        rss = sampler.stop()
        stderr_thread.join(timeout=2)
    if return_code != 0 or result is None:
        raise SystemExit(
            "workload failed "
            f"(exit {return_code}): {' '.join(arguments)}\n"
            + "\n".join(stderr_lines[-20:])
        )
    result["phases"] = phases
    result.update(rss)
    result["arguments"] = arguments
    return result


def collect_environment(lua: str, native_dir: Path) -> dict:
    environment = {
        "recorded_at": datetime.now().astimezone().isoformat(),
        "platform": platform.platform(),
        "system": platform.system(),
        "release": platform.release(),
        "machine": platform.machine(),
        "processor": platform.processor(),
        "cpu_count_logical": os.cpu_count(),
        "python": platform.python_version(),
        "lua_binary": lua,
        "native_dir": str(native_dir),
    }
    try:
        version = subprocess.run(
            [lua, "-v"], capture_output=True, text=True, timeout=10
        )
        environment["lua_version"] = (
            version.stdout or version.stderr
        ).strip()
    except (OSError, subprocess.TimeoutExpired):
        environment["lua_version"] = None
    if sys.platform.startswith("linux"):
        try:
            cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8")
            model = re.search(r"model name\s*:\s*(.+)", cpuinfo)
            environment["cpu_model"] = model.group(1).strip() if model else None
            meminfo = Path("/proc/meminfo").read_text(encoding="utf-8")
            total = re.search(r"MemTotal:\s*(\d+) kB", meminfo)
            environment["memory_total_bytes"] = (
                int(total.group(1)) * 1024 if total else None
            )
        except OSError:
            pass
        # Container CPU quota, when present, bounds every number below.
        for candidate in ("/sys/fs/cgroup/cpu.max",):
            try:
                environment["cgroup_cpu_max"] = Path(candidate).read_text(
                    encoding="utf-8"
                ).strip()
            except OSError:
                pass
        try:
            environment["load_average"] = list(os.getloadavg())
        except OSError:
            pass
        try:
            import resource

            environment["open_files_soft_limit"] = resource.getrlimit(
                resource.RLIMIT_NOFILE
            )[0]
        except (ImportError, OSError, ValueError):
            pass
    try:
        commit = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=ROOT, capture_output=True, text=True, timeout=10,
        ).stdout.strip()
        status = subprocess.run(
            ["git", "status", "--short"],
            cwd=ROOT, capture_output=True, text=True, timeout=10,
        ).stdout.strip()
        environment["git_commit"] = commit
        environment["git_worktree_dirty"] = bool(status)
    except (OSError, subprocess.TimeoutExpired):
        environment["git_commit"] = None
    return environment


def scenario_matrix(profile: str, port: int) -> list[list[str]]:
    """Ordered scenario argument lists for a profile (one process each)."""
    if profile == "quick":
        return [
            ["--scenario", "resident", "--residents", "0"],
            ["--scenario", "resident", "--residents", "1000"],
            [
                "--scenario", "sync_mixed", "--batches", "4",
                "--cycles-per-batch", "10", "--documents", "200",
            ],
            *(
                [
                    "--scenario", "worker_sweep", "--port", str(port),
                    "--workers", "4", "--concurrency", str(concurrency),
                    "--delay-ms", "50",
                ]
                for concurrency in (1, 4, 16)
            ),
            [
                # Short long-stream shape: first chunk at 50 ms, then
                # two more 100 ms apart, more streams than workers.
                "--scenario", "long_stream", "--port", str(port),
                "--workers", "2", "--concurrency", "4",
                "--delay-ms", "50", "--chunks", "3",
                "--chunk-interval-ms", "100",
            ],
            [
                "--scenario", "worker_pool_rss", "--port", str(port),
                "--workers", "16",
            ],
            [
                "--scenario", "overload", "--port", str(port),
                "--submissions", "24", "--delay-ms", "100",
            ],
            [
                "--scenario", "cancel", "--port", str(port),
                "--rounds", "1", "--queued-per-round", "4",
            ],
        ]
    return [
        *(
            ["--scenario", "resident", "--residents", str(residents)]
            for residents in (0, 1000, 10000, 20000)
        ),
        [
            "--scenario", "resident", "--residents", "10000",
            "--profile", "history",
        ],
        ["--scenario", "sync_mixed"],
        *(
            [
                "--scenario", "worker_sweep", "--port", str(port),
                "--workers", "4", "--concurrency", str(concurrency),
                "--delay-ms", "50",
            ]
            for concurrency in (1, 4, 8, 16, 32, 64)
        ),
        *(
            [
                "--scenario", "worker_sweep", "--port", str(port),
                "--workers", str(workers), "--concurrency", "32",
                "--delay-ms", "50",
            ]
            for workers in (1, 2, 8)
        ),
        [
            # Streaming shape: first chunk after 20 ms, then nine more
            # chunks 10 ms apart, so first-token and total separate.
            "--scenario", "worker_sweep", "--port", str(port),
            "--workers", "4", "--concurrency", "16",
            "--delay-ms", "20", "--chunks", "10",
            "--chunk-interval-ms", "10",
        ],
        [
            # RSS with many idle residents plus active concurrency.
            "--scenario", "worker_sweep", "--port", str(port),
            "--workers", "4", "--concurrency", "32",
            "--delay-ms", "50", "--idle-residents", "10000",
        ],
        *(
            # Worker scale (issue #105): does a thread per in-flight
            # request stay cheap at and past the old 64-worker cap?
            [
                "--scenario", "worker_sweep", "--port", str(port),
                "--workers", str(workers),
                "--concurrency", str(concurrency),
                "--delay-ms", "50",
            ]
            for workers, concurrency in (
                (16, 64), (16, 128), (32, 64), (32, 128),
                (64, 64), (64, 128), (128, 128), (128, 256),
                (256, 256),
            )
        ),
        *(
            # Long slow streams (issue #105): first chunk at 100 ms,
            # then one chunk every 500 ms for 10 s (21 chunks). A
            # stream holds its worker for the whole 10 s, so streams
            # past the worker count queue before their first chunk.
            # The last two rows repeat one shape with a sleeping poll
            # interval to separate busy-poll CPU from transport cost.
            [
                "--scenario", "long_stream", "--port", str(port),
                "--workers", str(workers),
                "--concurrency", str(concurrency),
                "--delay-ms", "100", "--chunks", "21",
                "--chunk-interval-ms", "500",
                "--poll-interval-ms", str(poll_interval_ms),
            ]
            for concurrency, workers, poll_interval_ms in (
                (8, 4, 0), (8, 8, 0),
                (16, 8, 0), (16, 16, 0),
                (32, 8, 0), (32, 16, 0), (32, 32, 0),
                (64, 16, 0), (64, 32, 0), (64, 64, 0),
                (32, 32, 1), (32, 32, 5),
            )
        ),
        *(
            # Idle worker-pool RSS by worker count (issue #105).
            [
                "--scenario", "worker_pool_rss", "--port", str(port),
                "--workers", str(workers),
            ]
            for workers in (4, 16, 64, 128, 256)
        ),
        ["--scenario", "overload", "--port", str(port)],
        ["--scenario", "cancel", "--port", str(port)],
    ]


def is_repeated(arguments: list[str]) -> bool:
    """Resident RSS is stable; load scenarios repeat for a median.

    Long-stream scenarios run once: each takes 10 to 40 s of wall time
    by construction and the provider delay is deterministic, so the
    concurrency itself is the sample count for its percentiles.
    """
    return not {"resident", "long_stream", "worker_pool_rss"} & set(
        arguments
    )


def mib(byte_count: float | None) -> str:
    if byte_count is None:
        return "n/a"
    return f"{byte_count / (1024 * 1024):.1f}"


def fmt(value: float, digits: int = 1) -> str:
    return f"{value:.{digits}f}"


def grouped(results: list[dict], scenario: str) -> list[list[dict]]:
    """Group repeats of the same scenario configuration together."""
    groups: dict[tuple, list[dict]] = {}
    order: list[tuple] = []
    for result in results:
        if result["scenario"] != scenario:
            continue
        key = tuple(result["arguments"])
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(result)
    return [groups[key] for key in order]


def med(group: list[dict], *path: str) -> float:
    values = []
    for result in group:
        value = result
        for step in path:
            value = value[step]
        values.append(float(value))
    return median(values)


def render_report(results: list[dict], environment: dict) -> str:
    lines = [
        "# Capacity characterization report",
        "",
        f"- Recorded: {environment['recorded_at']}",
        f"- Platform: {environment['platform']}",
        f"- CPU: {environment.get('cpu_model') or environment['processor']}"
        f" ({environment['cpu_count_logical']} logical)",
        f"- Lua: {environment.get('lua_version')}",
        f"- Git commit: {environment.get('git_commit')}"
        f" (dirty: {environment.get('git_worktree_dirty')})",
        "",
        "Load scenarios repeat and report the median run; resident "
        "RSS, long-stream, and worker-pool RSS scenarios run once. "
        "Latency percentiles are within one run. See "
        "benchmarks/aither/capacity/README.md for methodology and limits.",
        "",
    ]

    residents = grouped(results, "resident")
    if residents:
        lines += [
            "## Resident Aitherons: process RSS and Lua heap",
            "",
            "| Residents | Profile | RSS at barrier (MiB) | Peak RSS "
            "(MiB) | Lua heap (MiB) | Create (s) |",
            "| ---: | --- | ---: | ---: | ---: | ---: |",
        ]
        for group in residents:
            result = group[0]
            barrier = next(
                (
                    phase for phase in result["phases"]
                    if phase["name"] == "residents_created"
                ),
                {},
            )
            lines.append(
                f"| {result['residents']:,} | {result['profile']} "
                f"| {mib(barrier.get('rss_bytes'))} "
                f"| {mib(result.get('peak_rss_bytes'))} "
                f"| {fmt(result['lua_heap_kib'] / 1024, 2)} "
                f"| {fmt(result['create_seconds'], 3)} |"
            )
        lines.append("")

    sync = grouped(results, "sync_mixed")
    if sync:
        group = sync[0]
        result = group[0]
        lines += [
            "## Synchronous mixed load (fake providers, no network)",
            "",
            f"Corpus: {result['documents']:,} documents, "
            f"{result['dimensions']} dimensions, indexed in "
            f"{fmt(result['index_seconds'], 3)} s CPU. Per-operation "
            "latency is the median batch mean; percentiles are over "
            f"{result['batches']} batches of "
            f"{result['cycles_per_batch']} cycles. CPU time, one owner "
            "thread, zero simulated provider latency.",
            "",
            "| Operation | Operations | p50 (us/op) | p95 (us/op) "
            "| p99 (us/op) | Mean (us/op) |",
            "| --- | ---: | ---: | ---: | ---: | ---: |",
        ]
        labels = {
            "chat": "Chat",
            "stream_first": "Streaming first delta",
            "stream_total": "Streaming total",
            "tool": "Chat with host-tool loop",
            "retrieve": "Retrieval (limit 5)",
        }
        for name, label in labels.items():
            lines.append(
                f"| {label} | {result['operations'][name]['operations']:,} "
                f"| {fmt(med(group, 'operations', name, 'p50'))} "
                f"| {fmt(med(group, 'operations', name, 'p95'))} "
                f"| {fmt(med(group, 'operations', name, 'p99'))} "
                f"| {fmt(med(group, 'operations', name, 'mean'))} |"
            )
        lines += [
            "",
            f"Mixed throughput: "
            f"{fmt(med(group, 'operations_per_cpu_second'), 0)} "
            "operations per CPU second. Peak RSS "
            f"{mib(median([r['peak_rss_bytes'] or 0 for r in group]))} MiB.",
            "",
        ]

    sweeps = grouped(results, "worker_sweep")
    if sweeps:
        lines += [
            "## Worker pool: concurrency sweep (controlled loopback "
            "provider)",
            "",
            "Provider delay is held constant; queueing past the worker "
            "count is the measured effect. Latency is submit to first "
            "delta / terminal completion, 1 ms clock resolution.",
            "",
            "| Workers | Concurrency | Idle residents | Delay (ms) "
            "| Throughput (req/s) | First delta p50/p95/p99 (ms) "
            "| Total p50/p95/p99 (ms) | Peak pool queued "
            "| Queue wait avg/max (ms) | Process CPU (cores) "
            "| Peak RSS (MiB) |",
            "| ---: | ---: | ---: | ---: | ---: | --- | --- | ---: "
            "| --- | ---: | ---: |",
        ]
        for group in sweeps:
            result = group[0]
            lines.append(
                f"| {result['workers']} | {result['concurrency']} "
                f"| {result['idle_residents']:,} | {result['delay_ms']} "
                f"| {fmt(med(group, 'throughput_per_second'))} "
                f"| {fmt(med(group, 'first_delta_ms', 'p50'), 0)}/"
                f"{fmt(med(group, 'first_delta_ms', 'p95'), 0)}/"
                f"{fmt(med(group, 'first_delta_ms', 'p99'), 0)} "
                f"| {fmt(med(group, 'total_ms', 'p50'), 0)}/"
                f"{fmt(med(group, 'total_ms', 'p95'), 0)}/"
                f"{fmt(med(group, 'total_ms', 'p99'), 0)} "
                f"| {fmt(med(group, 'peak_pool_queued'), 0)} "
                f"| {fmt(med(group, 'queue_wait_ms', 'average'))}/"
                f"{fmt(med(group, 'queue_wait_ms', 'maximum'), 0)} "
                f"| {fmt(med(group, 'process_cpu_cores'), 2) if 'process_cpu_cores' in result else 'n/a'} "
                f"| {mib(median([r['peak_rss_bytes'] or 0 for r in group]))} |"
            )
        lines.append("")

    long_streams = grouped(results, "long_stream")
    if long_streams:
        lines += [
            "## Long slow streams: worker held for the whole stream",
            "",
            "First chunk after the delay, then one chunk per interval; "
            "each stream holds its worker until it completes, so "
            "concurrency past the worker count queues before the first "
            "chunk. Aggregate chunks/s is delivered delta events over "
            "the batch makespan. Process CPU is child-process CPU time "
            "over the collect loop, in cores: with a zero poll interval "
            "the owner thread busy-polls, so that column is dominated "
            "by polling while workers wait on the socket. Long-stream "
            "scenarios run once (deterministic delay, 10 s streams).",
            "",
            "| Workers | Concurrency | Poll interval (ms) "
            "| Makespan (s) | Aggregate chunks/s | Delta events "
            "| First delta p50/p95/p99 (ms) | Total p50/p95/p99 (ms) "
            "| Peak pool queued | Process CPU (cores) "
            "| Poll iterations/s | Peak RSS (MiB) |",
            "| ---: | ---: | ---: | ---: | ---: | ---: | --- | --- "
            "| ---: | ---: | ---: | ---: |",
        ]
        for group in long_streams:
            result = group[0]
            lines.append(
                f"| {result['workers']} | {result['concurrency']} "
                f"| {result['poll_interval_ms']} "
                f"| {fmt(result['makespan_ms'] / 1000)} "
                f"| {fmt(result['aggregate_chunks_per_second'])} "
                f"| {result['delta_events']} "
                f"| {fmt(result['first_delta_ms']['p50'], 0)}/"
                f"{fmt(result['first_delta_ms']['p95'], 0)}/"
                f"{fmt(result['first_delta_ms']['p99'], 0)} "
                f"| {fmt(result['total_ms']['p50'], 0)}/"
                f"{fmt(result['total_ms']['p95'], 0)}/"
                f"{fmt(result['total_ms']['p99'], 0)} "
                f"| {result['peak_pool_queued']} "
                f"| {fmt(result['process_cpu_cores'], 2)} "
                f"| {fmt(result['poll_iterations_per_second'], 0)} "
                f"| {mib(result.get('peak_rss_bytes'))} |"
            )
        lines.append("")

    pool_rss = grouped(results, "worker_pool_rss")
    if pool_rss:
        lines += [
            "## Worker-pool RSS by worker count",
            "",
            "RSS at a barrier before the pool exists and with the pool "
            "created and every worker idle, plus peak RSS of that "
            "process. Busy-pool RSS is the peak RSS column of the "
            "long-stream table above. VmSize includes reserved thread "
            "stacks; RSS is what is resident.",
            "",
            "| Workers | RSS before pool (MiB) | RSS pool idle (MiB) "
            "| Peak RSS (MiB) | Threads idle | VmSize idle (MiB) |",
            "| ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
        for group in pool_rss:
            result = group[0]
            phases = {phase["name"]: phase for phase in result["phases"]}
            before = phases.get("before_pool", {})
            idle = phases.get("pool_idle", {})
            lines.append(
                f"| {result['workers']} "
                f"| {mib(before.get('rss_bytes'))} "
                f"| {mib(idle.get('rss_bytes'))} "
                f"| {mib(result.get('peak_rss_bytes'))} "
                f"| {idle.get('threads') or 'n/a'} "
                f"| {mib(idle.get('vmsize_bytes'))} |"
            )
        lines.append("")

    overload = grouped(results, "overload")
    if overload:
        group = overload[0]
        result = group[0]
        lines += [
            "## Overload and recovery",
            "",
            f"Workers {result['workers']}, max_in_flight "
            f"{result['max_in_flight']}, max_queued "
            f"{result['max_queued']}, {result['submissions']} submissions "
            f"at {result['delay_ms']} ms provider delay. Accepted "
            f"{result['accepted']}, rejected {result['rejected']}, "
            f"states {result['states']}. Burst makespan "
            f"{fmt(med(group, 'burst_makespan_ms'), 0)} ms; accepted "
            "total latency p50/p95/p99 "
            f"{fmt(med(group, 'accepted_total_ms', 'p50'), 0)}/"
            f"{fmt(med(group, 'accepted_total_ms', 'p95'), 0)}/"
            f"{fmt(med(group, 'accepted_total_ms', 'p99'), 0)} ms; peak "
            f"pool queued {fmt(med(group, 'peak_pool_queued'), 0)}.",
            "",
            f"Recovery probe ({result['probe_concurrency']} concurrent, "
            f"{result['probe_delay_ms']} ms delay): baseline p50 "
            f"{fmt(med(group, 'baseline_probe_ms', 'p50'), 0)} ms, "
            f"after overload p50 "
            f"{fmt(med(group, 'recovery_probe_ms', 'p50'), 0)} ms. "
            f"Lua heap before/after burst "
            f"{fmt(med(group, 'heap_kib_before') / 1024, 2)}/"
            f"{fmt(med(group, 'heap_kib_after') / 1024, 2)} MiB; idle "
            f"diagnostics workers_busy={result['idle_workers_busy']}, "
            f"pool_queued={result['idle_pool_queued']}.",
            "",
        ]

    cancel = grouped(results, "cancel")
    if cancel:
        group = cancel[0]
        result = group[0]
        lines += [
            "## Cancellation",
            "",
            f"Workers {result['workers']}, {result['rounds']} rounds, "
            f"{result['queued_per_round']} queued per round. Time from "
            "cancel_execution to the CANCELLED completion, 1 ms clock "
            "resolution.",
            "",
            "| Target | Samples | p50 (ms) | p95 (ms) | p99 (ms) "
            "| Max (ms) |",
            "| --- | ---: | ---: | ---: | ---: | ---: |",
        ]
        for name, label in (
            ("queued_cancel_ms", "Queued in native pool"),
            ("inflight_cancel_ms", "In flight on a worker"),
        ):
            lines.append(
                f"| {label} | {result[name]['count']} "
                f"| {fmt(med(group, name, 'p50'), 0)} "
                f"| {fmt(med(group, name, 'p95'), 0)} "
                f"| {fmt(med(group, name, 'p99'), 0)} "
                f"| {fmt(med(group, name, 'max'), 0)} |"
            )
        lines += [
            "",
            "cancel_execution call cost: p50 "
            f"{fmt(med(group, 'cancel_call_us', 'p50'))} us, p95 "
            f"{fmt(med(group, 'cancel_call_us', 'p95'))} us (CPU time). "
            "Probe after cancellation: p50 "
            f"{fmt(med(group, 'probe_after_cancel_ms', 'p50'), 0)} ms, "
            f"states {result['probe_states']}.",
            "",
        ]
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--profile", choices=("full", "quick"), default="full"
    )
    parser.add_argument(
        "--repeat", type=int, default=3,
        help="repeats for load scenarios; report uses the median "
        "(default 3, resident RSS runs once)",
    )
    parser.add_argument("--lua", default=None, help="Lua 5.5 binary")
    parser.add_argument(
        "--native-dir", type=Path, default=ROOT / "build" / "native",
        help="native build directory containing lua/aither/transport",
    )
    parser.add_argument(
        "--output-dir", type=Path, default=None,
        help="default benchmarks/results/capacity/<run-id>",
    )
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be at least 1")

    lua = find_lua(args.lua)
    transport = args.native_dir / "lua" / "aither" / "transport"
    if not any(transport.glob("_native.*")):
        raise SystemExit(
            f"native transport not found under {transport}. Build the "
            "native runtime first (see docs/BUILDING.md), for example:\n"
            "  bash native/scripts/setup_lua_linux.sh\n"
            "  cmake -S native -B build/native "
            "-DCMAKE_BUILD_TYPE=Release "
            "-DLUA_INCLUDE_DIR=$PWD/native/.deps/lua-5.5.1/include "
            "-DLUA_LIBRARIES=$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0\n"
            "  cmake --build build/native"
        )

    server = ControlledProviderServer(("127.0.0.1", 0))
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()
    port = server.server_address[1]

    run_id = datetime.now().strftime("%Y%m%d-%H%M%S")
    output_dir = args.output_dir or (
        ROOT / "benchmarks" / "results" / "capacity" / run_id
    )
    output_dir.mkdir(parents=True, exist_ok=True)

    environment = collect_environment(lua, args.native_dir)
    environment["profile"] = args.profile
    environment["repeat"] = args.repeat
    results: list[dict] = []
    try:
        matrix = scenario_matrix(args.profile, port)
        total_runs = sum(
            args.repeat if is_repeated(item) else 1 for item in matrix
        )
        run_number = 0
        for arguments in matrix:
            repeats = args.repeat if is_repeated(arguments) else 1
            for repeat_index in range(repeats):
                run_number += 1
                label = " ".join(arguments)
                print(f"[{run_number}/{total_runs}] {label}", flush=True)
                result = run_scenario(lua, args.native_dir, arguments)
                result["repeat_index"] = repeat_index
                results.append(result)
    finally:
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=2)

    environment["controlled_server"] = {
        "total_requests": server.total_requests,
        "peak_active_requests": server.peak_active_requests,
    }
    report = render_report(results, environment)
    (output_dir / "environment.json").write_text(
        json.dumps(environment, indent=2) + "\n", encoding="utf-8"
    )
    (output_dir / "results.json").write_text(
        json.dumps(results, indent=2) + "\n", encoding="utf-8"
    )
    (output_dir / "report.md").write_text(report, encoding="utf-8")
    print()
    print(report)
    print(f"Results written to {output_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
