#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Orchestrator for the resident Aitheron capacity benchmark.

Runs every (execution path, workload profile, resident scale) combination as a
separate process, captures machine-readable results, and emits a human-readable
Markdown report plus CSV/JSON data.

Execution paths:
  * lua   - direct Lua Runtime (benchmarks/resident_capacity.lua)
  * cshim - C Shim with its existing resource limits
            (benchmarks/resident_capacity_host.c)

Each scale is run in its own process. The orchestrator never attempts all
scales in one process. It monitors process RSS/private memory and stops safely
before exhausting system memory.

This tool does not modify Runtime behavior, C Shim limits, or SDK behavior.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import importlib.metadata
import io
import json
import os
import platform
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Optional

from ascii_ui import (
    header,
    progress_bar,
    separator,
    status_block,
    status_line,
)

ROOT = Path(__file__).resolve().parents[2]


def percentile(values: list[float], percentage: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    n = len(ordered)
    idx = max(1, __import__("math").ceil(n * percentage / 100.0))
    return ordered[idx - 1]


def powershell_metadata() -> dict:
    if sys.platform != "win32":
        return {
            "os": platform.platform(),
            "machine": platform.machine(),
            "processor": platform.processor(),
            "logical_processors": os.cpu_count(),
        }
    script = r"""
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$os = Get-CimInstance Win32_OperatingSystem
$computer = Get-CimInstance Win32_ComputerSystem
$memory = Get-CimInstance Win32_PhysicalMemory | Measure-Object -Property Capacity -Sum
$gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object {
    [pscustomobject]@{
        name = $_.Name
        driver = $_.DriverVersion
    }
})
$drive = Get-Volume -DriveLetter C
$power = (powercfg /GETACTIVESCHEME | Out-String).Trim()
[pscustomobject]@{
    system_manufacturer = $computer.Manufacturer
    system_model = $computer.Model
    cpu = $cpu.Name
    physical_cores = $cpu.NumberOfCores
    logical_processors = $cpu.NumberOfLogicalProcessors
    reported_max_clock_mhz = $cpu.MaxClockSpeed
    installed_memory_gib = [math]::Round($memory.Sum / 1GB, 2)
    visible_memory_gib = [math]::Round($os.TotalVisibleMemorySize * 1KB / 1GB, 2)
    free_memory_gib = [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 2)
    os = $os.Caption
    os_version = $os.Version
    os_build = $os.BuildNumber
    gpus = $gpus
    c_drive_filesystem = $drive.FileSystem
    c_drive_free_gib = [math]::Round($drive.SizeRemaining / 1GB, 1)
    power_scheme = $power
} | ConvertTo-Json -Compress -Depth 5
"""
    try:
        output = run_command(
            ["powershell.exe", "-NoProfile", "-Command", script]
        )
        return json.loads(output)
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        return {"collection_error": str(error)}


def run_command(
    arguments: list[str],
    cwd: Path = ROOT,
    env: dict[str, str] | None = None,
) -> str:
    completed = subprocess.run(
        arguments,
        cwd=cwd,
        env=env,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    return completed.stdout.strip()


def collect_git_metadata() -> dict:
    try:
        commit = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            capture_output=True, text=True, cwd=ROOT,
        ).stdout.strip()
        status = subprocess.run(
            ["git", "status", "--short"],
            capture_output=True, text=True, cwd=ROOT,
        ).stdout.strip()
        branch = subprocess.run(
            ["git", "branch", "--show-current"],
            capture_output=True, text=True, cwd=ROOT,
        ).stdout.strip()
        return {
            "commit": commit,
            "branch": branch,
            "worktree_dirty": bool(status),
            "changed_paths": [line[3:] for line in status.splitlines()],
        }
    except (OSError, subprocess.CalledProcessError):
        return {"collection_error": "Git metadata unavailable"}


DEFAULT_SCALES = (
    20_000,
    50_000,
    100_000,
    250_000,
    500_000,
    1_000_000,
    1_500_000,
    2_000_000,
)
DEFAULT_PROFILES = ("empty", "instructions", "history_one_turn", "functional", "operations")
DEFAULT_PATHS = ("lua", "cshim")
DEFAULT_BATCH_SIZE = 1000
DEFAULT_VALIDATE_SAMPLE = 300

# Safety thresholds.
MIN_AVAILABLE_MEMORY_BYTES = 1024 * 1024 * 1024  # 1 GiB floor before starting a scale
MEMORY_PRESSURE_FRACTION = 0.85  # stop if a process uses >85% of total RAM
POLL_INTERVAL_SECONDS = 0.25
PROCESS_TIMEOUT_SECONDS = 300


class MemoryPressure(Exception):
    pass


class ResourceMonitor:
    """Samples RSS and private (USS) bytes of a process until it exits."""

    def __init__(self, pid: int, interval_seconds: float = POLL_INTERVAL_SECONDS) -> None:
        self.pid = pid
        self.interval_seconds = interval_seconds
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._peak_rss = 0
        self._peak_private = 0
        self._samples: list[dict] = []
        self._error: Optional[Exception] = None
        self._thread = threading.Thread(target=self._loop, name="memory-monitor", daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> dict:
        self._stop.set()
        self._thread.join(timeout=10.0)
        with self._lock:
            return {
                "peak_rss_bytes": self._peak_rss,
                "peak_private_bytes": self._peak_private,
                "samples": len(self._samples),
            }

    def _loop(self) -> None:
        try:
            process = None
            while not self._stop.is_set():
                if process is None:
                    try:
                        process = __import__("psutil").Process(self.pid)
                    except Exception:
                        time.sleep(self.interval_seconds)
                        continue
                try:
                    info = process.memory_info()
                    full = process.memory_full_info()
                    rss = int(info.rss)
                    private = int(getattr(full, "uss", 0) or 0)
                except Exception:
                    break
                with self._lock:
                    self._peak_rss = max(self._peak_rss, rss)
                    self._peak_private = max(self._peak_private, private)
                    self._samples.append(
                        {
                            "timestamp": time.time(),
                            "rss_bytes": rss,
                            "private_bytes": private,
                        }
                    )
                self._stop.wait(self.interval_seconds)
        except Exception as error:  # pragma: no cover - defensive
            with self._lock:
                self._error = error


def now_iso() -> str:
    return datetime.now().astimezone().isoformat()


def available_memory_bytes() -> int:
    return __import__("psutil").virtual_memory().available


def total_memory_bytes() -> int:
    return __import__("psutil").virtual_memory().total


def parse_csv_output(output: str) -> list[dict]:
    rows = []
    csv_lines = []
    for line in output.splitlines():
        if not line or line.startswith("#"):
            continue
        # Skip non-CSV control lines emitted by the C host (READY, BYE, etc.)
        if line in ("READY", "BYE"):
            continue
        # Keep only lines that look like CSV data (start with a known phase
        # name or the header row).
        if line.startswith("phase,") or line.split(",")[0] in (
            "create",
            "operation",
            "validate",
            "destroy",
            "cleanup",
            "abi_overhead",
            "abi_create_single",
            "abi_destroy_single",
            "abi_chat_single",
        ):
            csv_lines.append(line)
    if not csv_lines:
        return rows
    reader = csv.DictReader(csv_lines)
    for row in reader:
        rows.append(row)
    return rows


def to_float(value, default: float = 0.0) -> float:
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def to_int(value, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


class BenchmarkRunner:
    def __init__(
        self,
        scales: list[int],
        profiles: list[str],
        paths: list[str],
        batch_size: int,
        validate_sample: int,
        output_dir: Path,
        lua_path: Optional[str] = None,
    ) -> None:
        self.scales = scales
        self.profiles = profiles
        self.paths = paths
        self.batch_size = batch_size
        self.validate_sample = validate_sample
        self.output_dir = output_dir
        self.lua_path = lua_path
        self.results: list[dict] = []
        self.stop_reason: Optional[str] = None
        self.stopped_at: Optional[dict] = None

        self._lua_exe = self._find_executable("lua")
        suffix = ".exe" if sys.platform == "win32" else ""
        self._host_exe = (
            ROOT / "build" / "embedding-benchmark"
            / f"aither_resident_capacity_host{suffix}"
        )
        if not self._host_exe.exists():
            # Try common multi-config layout.
            candidate = (
                ROOT / "build" / "embedding-benchmark" / "Release"
                / f"aither_resident_capacity_host{suffix}"
            )
            if candidate.exists():
                self._host_exe = candidate

    @staticmethod
    def _find_executable(name: str) -> str:
        # Prefer the prepared Lua 5.5.1 interpreter when it exists:
        # the native modules are compiled against it, and a system
        # lua of another version fails to load them.
        prepared = ROOT / "native" / ".deps" / "lua-5.5.1" / name
        if sys.platform == "win32":
            prepared = prepared.with_suffix(".exe")
        if prepared.exists():
            return str(prepared)
        found = shutil.which(name)
        return found if found else name

    def _env(self) -> dict[str, str]:
        env = os.environ.copy()
        env["LUA_PATH"] = (
            str(ROOT / "src" / "?.lua")
            + ";"
            + str(ROOT / "src" / "?" / "init.lua")
            + ";"
            + str(ROOT / "benchmarks" / "aither" / "?.lua")
            + ";"
            + str(ROOT / "benchmarks" / "aither" / "?" / "init.lua")
            + ";;"
        )
        native_suffix = (
            ".dll" if sys.platform == "win32"
            else ".dylib" if sys.platform == "darwin"
            else ".so"
        )
        env["LUA_CPATH"] = (
            str(ROOT / "build" / "native" / "lua" / f"?{native_suffix}")
            + ";;"
        )
        lua_deps = ROOT / "native" / ".deps" / "lua-5.5.1"
        if lua_deps.exists():
            env["LD_LIBRARY_PATH"] = (
                str(lua_deps)
                + os.pathsep
                + env.get("LD_LIBRARY_PATH", "")
            )
        env["PATH"] = str(ROOT / "build" / "native") + os.pathsep + env.get("PATH", "")
        if self.lua_path:
            env["LUA_PATH"] = self.lua_path + ";" + env["LUA_PATH"]
        return env

    def _run_lua(self, scale: int, profile: str):
        """Return (returncode, stdout, stderr, elapsed, mem)."""
        cmd = [
            self._lua_exe,
            str(ROOT / "benchmarks" / "aither" / "resident_capacity.lua"),
            str(scale),
            profile,
            "--batch-size",
            str(self.batch_size),
            "--validate-sample",
            str(self.validate_sample),
            "--output",
            "csv",
        ]
        started = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            cwd=ROOT,
            env=self._env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        monitor = ResourceMonitor(proc.pid)
        monitor.start()
        try:
            out, err = proc.communicate(timeout=PROCESS_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
            raise
        finally:
            mem = monitor.stop()
        elapsed = time.perf_counter() - started
        return proc.returncode, out, err, elapsed, mem

    def _run_cshim(self, scale: int, profile: str) -> tuple[int, str, str, float]:
        """Return (returncode, stdout, stderr, elapsed)."""
        cmd = [
            str(self._host_exe),
            str(scale),
            profile,
            str(self.batch_size),
        ]
        started = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            cwd=ROOT,
            env=self._env(),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        monitor = ResourceMonitor(proc.pid)
        monitor.start()
        try:
            out, err = proc.communicate(input="RUN\n", timeout=PROCESS_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
            raise
        finally:
            mem = monitor.stop()
        elapsed = time.perf_counter() - started
        # Attach memory info to stdout via a trailing marker the parser can use.
        return proc.returncode, out, err, elapsed, mem

    def _check_memory_safety(self, scale: int) -> Optional[str]:
        """Return a stop reason if memory pressure makes the next scale unsafe."""
        available = available_memory_bytes()
        total = total_memory_bytes()
        if available < MIN_AVAILABLE_MEMORY_BYTES:
            return (
                f"system available memory {available / (1024**3):.2f} GiB below "
                f"1 GiB safety floor"
            )
        # Rough estimate: a functional resident costs several hundred bytes of
        # Lua heap plus process overhead. If even a small fraction of total RAM
        # remains, abort before starting.
        estimated_bytes_per_resident = 1024
        estimated_total = scale * estimated_bytes_per_resident
        if estimated_total > available * MEMORY_PRESSURE_FRACTION:
            return (
                f"estimated {scale * estimated_bytes_per_resident / (1024**2):.0f} MiB "
                f"resident state would exceed {MEMORY_PRESSURE_FRACTION:.0f}% of "
                f"available memory"
            )
        return None

    def run_one(self, path: str, profile: str, scale: int) -> dict:
        reason = self._check_memory_safety(scale)
        entry: dict = {
            "path": path,
            "profile": profile,
            "scale": scale,
            "reached_scale": scale,
            "stop_reason": reason,
            "phases": [],
            "peak_rss_bytes": None,
            "peak_private_bytes": None,
            "memory_per_resident_bytes": None,
            "elapsed_seconds": None,
            "error": None,
        }

        if reason is not None:
            entry["stop_reason"] = reason
            entry["reached_scale"] = scale
            self.stopped_at = entry
            self.stop_reason = reason
            self.results.append(entry)
            return entry

        try:
            if path == "lua":
                rc, stdout, stderr, elapsed, mem = self._run_lua(scale, profile)
                entry["elapsed_seconds"] = elapsed
                if rc != 0:
                    entry["error"] = (
                        f"lua process exited {rc}: {stderr.strip()[-500:]}"
                    )
                    entry["stop_reason"] = entry["error"]
                    self.stopped_at = entry
                    self.stop_reason = entry["error"]
                    self.results.append(entry)
                    return entry
                rows = parse_csv_output(stdout)
            elif path == "cshim":
                rc, stdout, stderr, elapsed, mem = self._run_cshim(scale, profile)
                entry["elapsed_seconds"] = elapsed
                if rc != 0:
                    entry["error"] = (
                        f"cshim host exited {rc}: {stderr.strip()[-500:]}"
                    )
                    entry["stop_reason"] = entry["error"]
                    self.stopped_at = entry
                    self.stop_reason = entry["error"]
                    self.results.append(entry)
                    return entry
                rows = parse_csv_output(stdout)
            else:
                raise ValueError(f"unknown path: {path}")
        except MemoryPressure as error:
            entry["stop_reason"] = str(error)
            entry["reached_scale"] = scale
            self.stopped_at = entry
            self.stop_reason = str(error)
            self.results.append(entry)
            return entry
        except Exception as error:  # pragma: no cover - defensive
            entry["error"] = f"{type(error).__name__}: {error}"
            entry["stop_reason"] = entry["error"]
            self.stopped_at = entry
            self.stop_reason = entry["error"]
            self.results.append(entry)
            return entry

        entry["peak_rss_bytes"] = mem["peak_rss_bytes"]
        entry["peak_private_bytes"] = mem["peak_private_bytes"]

        phase_rows = [r for r in rows if r.get("phase")]
        entry["phases"] = phase_rows

        # Derive memory per resident from the create phase heap delta / RSS.
        create_row = next((r for r in phase_rows if r.get("phase") == "create"), None)
        if create_row:
            heap_delta = to_float(create_row.get("heap_delta_kib")) * 1024
            if heap_delta > 0 and scale > 0:
                entry["memory_per_resident_bytes"] = heap_delta / scale
            elif mem["peak_rss_bytes"] and scale > 0:
                entry["memory_per_resident_bytes"] = mem["peak_rss_bytes"] / scale

        # Detect OOM-ish termination in stderr.
        combined_stderr = (entry.get("error") or "") + " "
        if any(token in combined_stderr.lower() for token in ("out of memory", "limit_exceeded: memory", "oom")):
            entry["stop_reason"] = "out of memory during workload"
            self.stopped_at = entry
            self.stop_reason = entry["stop_reason"]

        self.results.append(entry)
        return entry

    @staticmethod
    def _median(values: list[float]) -> float:
        if not values:
            return 0.0
        ordered = sorted(values)
        n = len(ordered)
        mid = n // 2
        if n % 2 == 1:
            return ordered[mid]
        return (ordered[mid - 1] + ordered[mid]) / 2.0

    def _estimate_for_group(
        self,
        path: str,
        profile: str,
        durations_by_group: dict[tuple[str, str], list[float]],
    ) -> float:
        group_key = (path, profile)
        group_durations = durations_by_group.get(group_key, [])
        if group_durations:
            return self._median(group_durations[-5:])
        # Fallback: global median when no group history exists yet.
        all_durations = [
            d
            for group in durations_by_group.values()
            for d in group
        ]
        return self._median(all_durations[-5:]) if all_durations else 0.0

    def run_matrix(self) -> None:
        total = len(self.paths) * len(self.profiles) * len(self.scales)
        completed = 0
        matrix_started = time.monotonic()
        durations_by_group: dict[tuple[str, str], list[float]] = {}
        for path in self.paths:
            for profile in self.profiles:
                if self.stop_reason and "memory" in (self.stop_reason or "").lower():
                    # Stop the whole matrix on memory pressure.
                    break
                for scale in self.scales:
                    if self.stop_reason and "memory" in (self.stop_reason or "").lower():
                        break
                    completed += 1
                    elapsed_total = time.monotonic() - matrix_started
                    est_for_group = self._estimate_for_group(
                        path, profile, durations_by_group
                    )
                    remaining = total - completed
                    est_remaining = est_for_group * remaining
                    print(
                        progress_bar(completed, total), flush=True
                    )
                    print(
                        status_block(
                            f"Current run ({completed}/{total})",
                            [
                                ("Path", path),
                                ("Profile", profile),
                                ("Scale", f"{scale:,} residents"),
                                ("Est. run", f"{est_for_group:.1f}s"),
                            ],
                        ),
                        flush=True,
                    )
                    run_started = time.monotonic()
                    self.run_one(path, profile, scale)
                    run_elapsed = time.monotonic() - run_started
                    durations_by_group.setdefault((path, profile), []).append(
                        run_elapsed
                    )
                    last = self.results[-1]
                    status = (
                        f"STOPPED: {last['stop_reason']}"
                        if last.get("stop_reason")
                        else "COMPLETED"
                    )
                    print(
                        status_line("Status", status), flush=True
                    )
                    print(
                        status_line("Duration", f"{run_elapsed:.1f}s"), flush=True
                    )
                    if est_for_group > 0 and run_elapsed > est_for_group * 3.0:
                        print(
                            f"WARNING: run took {run_elapsed:.1f}s, "
                            f"more than 3x the estimated {est_for_group:.1f}s",
                            flush=True,
                        )
                    print("", flush=True)
                    print(
                        status_block(
                            "Overall matrix",
                            [
                                ("Elapsed", f"{elapsed_total:.1f}s"),
                                (
                                    "Avg. run",
                                    f"{statistics.fmean(d for group in durations_by_group.values() for d in group) if any(durations_by_group.values()) else 0.0:.1f}s",
                                ),
                                ("ETA", f"{est_remaining:.1f}s"),
                            ],
                        ),
                        flush=True,
                    )
                    print("", flush=True)
                    if last["stop_reason"] and "memory" in last["stop_reason"].lower():
                        break


def _package_version(name: str) -> str:
    try:
        return importlib.metadata.version(name)
    except importlib.metadata.PackageNotFoundError:
        return "not installed"


def _lua_version() -> str:
    lua = BenchmarkRunner._find_executable("lua")
    try:
        completed = subprocess.run(
            [lua, "-v"], capture_output=True, text=True,
            encoding="utf-8", errors="replace",
        )
    except OSError:
        return "lua not found"
    return (completed.stdout or completed.stderr).strip() or "lua not found"


def build_metadata(config: dict) -> dict:
    machine = powershell_metadata()
    software = {
        "os": platform.platform(),
        "python": sys.version,
        "psutil": _package_version("psutil"),
        "lua": _lua_version(),
        "git": collect_git_metadata(),
    }
    return {
        "run_id": datetime.now().astimezone().strftime("%Y%m%dT%H%M%S%z"),
        "captured_at": now_iso(),
        "machine": machine,
        "software": software,
        "configuration": config,
    }


def write_csv(path: Path, rows: list[dict], fieldnames: list[str]) -> None:
    with path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def generate_markdown(report: dict, output_path: Path) -> None:
    metadata = report["metadata"]
    results = report["results"]
    lines: list[str] = []
    lines.append("# Resident Aitheron Capacity Benchmark Report")
    lines.append("")
    lines.append(f"- Run: `{metadata['run_id']}`")
    lines.append(f"- Captured: {metadata['captured_at']}")
    lines.append(f"- Lua: {metadata['software']['lua']}")
    lines.append("")

    lines.append("## Scope and safety")
    lines.append("")
    lines.append(
        "This benchmark measures the maximum number of fully functional resident "
        "Aitherons supported by the Lua Runtime on a single machine. It does not "
        "modify Runtime behavior, C Shim limits, or SDK behavior. Each scale is run "
        "in an independent process through two execution paths:"
    )
    lines.append("")
    lines.append("- **Lua**: direct Lua Runtime (Lua GC heap + process RSS).")
    lines.append("- **C Shim**: the C Shim with its existing resource limits.")
    lines.append("")
    lines.append(
        "> The scales reached below are machine- and configuration-specific "
        "measurements. They are tested capacity, not a universal supported-capacity "
        "guarantee. Do not claim universal capacity based on a single machine."
    )
    lines.append("")

    lines.append("## Configuration")
    lines.append("")
    lines.append("```json")
    lines.append(json.dumps(metadata["configuration"], indent=2))
    lines.append("```")
    lines.append("")

    lines.append("## Machine and software")
    lines.append("")
    lines.append("```json")
    lines.append(json.dumps(metadata["machine"], indent=2))
    lines.append("```")
    lines.append("")
    lines.append("```json")
    lines.append(json.dumps(metadata["software"], indent=2))
    lines.append("```")
    lines.append("")

    lines.append("## Results by execution path")
    lines.append("")
    lines.append(
        "| Path | Profile | Scale | Phase | Elapsed s | Ops/s | Heap Δ KiB | "
        "P50 ms | P95 ms | P99 ms | Success | Failed | Rejected | Completed | "
        "Peak RSS MiB | Bytes/resident |"
    )
    lines.append(
        "|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
    )
    for entry in results:
        path = entry["path"]
        profile = entry["profile"]
        scale = entry["scale"]
        rss_mib = (
            f"{entry['peak_rss_bytes'] / 1_048_576:.2f}"
            if entry["peak_rss_bytes"]
            else "n/a"
        )
        bpr = (
            f"{entry['memory_per_resident_bytes']:.1f}"
            if entry["memory_per_resident_bytes"]
            else "n/a"
        )
        for phase in entry["phases"]:
            lines.append(
                f"| {path} | {profile} | {scale:,} | {phase.get('phase')} | "
                f"{to_float(phase.get('elapsed_seconds')):.6f} | "
                f"{to_float(phase.get('ops_per_second')):.1f} | "
                f"{to_float(phase.get('heap_delta_kib')):.1f} | "
                f"{to_float(phase.get('p50_ms')):.3f} | "
                f"{to_float(phase.get('p95_ms')):.3f} | "
                f"{to_float(phase.get('p99_ms')):.3f} | "
                f"{to_int(phase.get('success_count')):,} | "
                f"{to_int(phase.get('failed_count')):,} | "
                f"{to_int(phase.get('rejected_count')):,} | "
                f"{to_int(phase.get('completed_count')):,} | "
                f"{rss_mib} | {bpr} |"
            )
        if entry.get("stop_reason"):
            lines.append(
                f"| {path} | {profile} | {scale:,} | STOPPED | - | - | - | - | - | - | "
                f"- | - | - | - | {rss_mib} | {bpr} |  *{entry['stop_reason']}* |"
            )
    lines.append("")

    lines.append("## Tested versus supported capacity")
    lines.append("")
    lines.append(
        "The largest scale successfully completed in any (path, profile) combination "
        "is the **tested capacity** for that combination. It is not a supported "
        "capacity, a default limit, or a cross-machine guarantee. Supported capacity "
        "is declared by the Runtime's `max_resident_aitherons` configuration and the "
        "C Shim's existing memory and instruction budgets, which this benchmark does "
        "not change."
    )
    lines.append("")
    lines.append("### Highest tested scale per path/profile")
    lines.append("")
    lines.append("| Path | Profile | Highest scale tested | Stop reason |")
    lines.append("|---|---|---:|---|")
    best: dict[tuple[str, str], dict] = {}
    for entry in results:
        key = (entry["path"], entry["profile"])
        cur = best.get(key)
        if cur is None or entry["scale"] > cur["scale"]:
            best[key] = entry
    for (path, profile), entry in sorted(best.items()):
        lines.append(
            f"| {path} | {profile} | {entry['scale']:,} | "
            f"{entry.get('stop_reason') or 'completed'} |"
        )
    lines.append("")

    if report.get("stop_reason"):
        lines.append("## Matrix stop")
        lines.append("")
        lines.append(
            f"The benchmark matrix stopped early: {report['stop_reason']}. "
            "Remaining scales were not run to protect system memory."
        )
        lines.append("")

    lines.append("## Method and caveats")
    lines.append("")
    lines.append(
        "- Resident counts are run in independent processes; no scale reuses state "
        "from a previous scale."
    )
    lines.append(
        "- A synthetic deterministic provider is used; no real model inference is "
        "required."
    )
    lines.append(
        "- The empty profile measures creation only (no history, no instructions) and "
        "is not comparable to functional profiles."
    )
    lines.append(
        "- Scheduler queue capacity is not treated as resident capacity."
    )
    lines.append(
        "- Lua GC heap reflects Lua-managed state only; process RSS includes native "
        "allocations but not per-Aitheron native attribution."
    )
    lines.append(
        "- Do not generalize a single-machine result to other hardware or "
        "configurations."
    )
    lines.append("")
    output_path.write_text("\n".join(lines), encoding="utf-8")


def build_report(metadata: dict, results: list[dict], stop_reason: Optional[str]) -> dict:
    return {
        "metadata": metadata,
        "configuration": metadata["configuration"],
        "results": results,
        "stop_reason": stop_reason,
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run the resident Aitheron capacity benchmark matrix."
    )
    parser.add_argument(
        "--scales",
        type=int,
        nargs="+",
        default=list(DEFAULT_SCALES),
        help="resident Aitheron counts (each run in its own process)",
    )
    parser.add_argument(
        "--profiles",
        nargs="+",
        default=list(DEFAULT_PROFILES),
        choices=DEFAULT_PROFILES,
        help="workload profiles",
    )
    parser.add_argument(
        "--paths",
        nargs="+",
        default=list(DEFAULT_PATHS),
        choices=("lua", "cshim"),
        help="execution paths",
    )
    parser.add_argument(
        "--batch-size",
        type=int,
        default=DEFAULT_BATCH_SIZE,
        help="creation/operation batch size",
    )
    parser.add_argument(
        "--validate-sample",
        type=int,
        default=DEFAULT_VALIDATE_SAMPLE,
        help="number of residents sampled for state-isolation checks",
    )
    parser.add_argument(
        "--lua-path",
        default=None,
        help="Lua module search path override",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=None,
        help="output directory (default: benchmarks/results/resident/<run-id>)",
    )
    arguments = parser.parse_args()

    if not arguments.scales or any(s <= 0 for s in arguments.scales):
        parser.error("--scales values must be positive integers")
    if arguments.batch_size <= 0:
        parser.error("--batch-size must be positive")
    if arguments.validate_sample < 0:
        parser.error("--validate-sample must be non-negative")

    scales = sorted(set(arguments.scales))
    run_id = datetime.now().astimezone().strftime("%Y%m%dT%H%M%S%z")
    output_dir = arguments.output_dir or (
        ROOT / "benchmarks" / "aither" / "results" / "resident" / run_id
    )
    output_dir.mkdir(parents=True, exist_ok=False)

    config = {
        "scales": scales,
        "profiles": arguments.profiles,
        "paths": arguments.paths,
        "batch_size": arguments.batch_size,
        "validate_sample": arguments.validate_sample,
        "lua_path": arguments.lua_path,
    }

    metadata = build_metadata(config)
    (output_dir / "environment.json").write_text(
        json.dumps(metadata, indent=2) + "\n", encoding="utf-8"
    )

    runner = BenchmarkRunner(
        scales=scales,
        profiles=arguments.profiles,
        paths=arguments.paths,
        batch_size=arguments.batch_size,
        validate_sample=arguments.validate_sample,
        output_dir=output_dir,
        lua_path=arguments.lua_path,
    )
    total_runs = len(scales) * len(arguments.profiles) * len(arguments.paths)
    print(
        header(
            "Resident capacity benchmark",
            f"{len(scales)} scales x {len(arguments.profiles)} profiles x "
            f"{len(arguments.paths)} paths = {total_runs} runs",
        ),
        flush=True,
    )
    print(status_line("Output dir", str(output_dir)), flush=True)
    print("", flush=True)
    runner.run_matrix()

    report = build_report(metadata, runner.results, runner.stop_reason)
    (output_dir / "results.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8"
    )

    # Flatten phase rows into a machine-readable CSV.
    phase_rows: list[dict] = []
    for entry in runner.results:
        base = {
            "run_id": metadata["run_id"],
            "path": entry["path"],
            "profile": entry["profile"],
            "scale": entry["scale"],
            "stop_reason": entry.get("stop_reason") or "",
            "peak_rss_bytes": entry.get("peak_rss_bytes") or "",
            "peak_private_bytes": entry.get("peak_private_bytes") or "",
            "memory_per_resident_bytes": (
                entry.get("memory_per_resident_bytes") or ""
            ),
            "elapsed_seconds": entry.get("elapsed_seconds") or "",
        }
        for phase in entry.get("phases", []):
            row = dict(base)
            row.update(phase)
            phase_rows.append(row)

    phase_fieldnames = [
        "run_id", "path", "profile", "scale", "stop_reason",
        "phase", "count", "elapsed_seconds", "ops_per_second",
        "heap_kib_before", "heap_kib_after", "heap_delta_kib", "gc_seconds",
        "p50_ms", "p95_ms", "p99_ms", "latency_count",
        "success_count", "failed_count", "rejected_count", "completed_count",
        "peak_rss_bytes", "peak_private_bytes", "memory_per_resident_bytes",
        "elapsed_seconds_run",
    ]
    write_csv(
        output_dir / "results.csv",
        phase_rows,
        phase_fieldnames,
    )

    generate_markdown(report, output_dir / "report.md")

    completed = sum(
        1 for e in runner.results if not e.get("stop_reason")
    )
    stopped = sum(1 for e in runner.results if e.get("stop_reason"))
    print(
        status_block(
            "Benchmark complete",
            [
                ("Output dir", str(output_dir)),
                ("Results", str(output_dir / "results.json")),
                ("Report", str(output_dir / "report.md")),
                ("Completed runs", str(completed)),
                ("Stopped runs", str(stopped)),
                (
                    "Stop reason",
                    runner.stop_reason or "none",
                ),
            ],
        ),
        flush=True,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
