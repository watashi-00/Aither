import csv
import datetime
import json
import math
import os
import psutil
import statistics
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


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


def optional_command(arguments: list[str]) -> str | None:
    try:
        return run_command(arguments)
    except (OSError, subprocess.CalledProcessError):
        return None


def powershell_metadata() -> dict:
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


def gpu_snapshot() -> dict | None:
    try:
        output = run_command(
            [
                "nvidia-smi",
                "--query-gpu=name,driver_version,memory.total,memory.used,"
                "utilization.gpu,temperature.gpu,power.draw",
                "--format=csv,noheader,nounits",
            ]
        )
    except (OSError, subprocess.CalledProcessError):
        return None

    fields = next(csv.reader([output], skipinitialspace=True))
    if len(fields) != 7:
        return {"raw": output}
    return {
        "name": fields[0],
        "driver": fields[1],
        "memory_total_mib": fields[2],
        "memory_used_mib": fields[3],
        "utilization_percent": fields[4],
        "temperature_c": fields[5],
        "power_watts": fields[6],
    }


def gpu_process_snapshot() -> dict:
    script = r"""
$ErrorActionPreference = 'Stop'
$processes = @{}
$engineSamples = (Get-Counter -Counter '\GPU Engine(*)\Utilization Percentage').CounterSamples
$memorySamples = (Get-Counter -Counter @(
    '\GPU Process Memory(*)\Dedicated Usage',
    '\GPU Process Memory(*)\Shared Usage'
)).CounterSamples
foreach ($sample in $engineSamples) {
    $match = [regex]::Match($sample.InstanceName, '^pid_(\d+)_')
    if (-not $match.Success) { continue }
    $processId = [int]$match.Groups[1].Value
    if (-not $processes.ContainsKey($processId)) {
        $processes[$processId] = [pscustomobject]@{
            pid = $processId
            engine_utilization_percent = 0.0
            engine_count = 0
            engine_types = @()
            adapter_luids = @()
            dedicated_memory_bytes = 0
            shared_memory_bytes = 0
        }
    }
    $entry = $processes[$processId]
    $adapterMatch = [regex]::Match(
        $sample.InstanceName,
        'luid_([^_]+_[^_]+)_phys_'
    )
    if ($adapterMatch.Success) {
        $adapterLuid = $adapterMatch.Groups[1].Value
        if ($entry.adapter_luids -notcontains $adapterLuid) {
            $entry.adapter_luids += $adapterLuid
        }
    }
    $entry.engine_count++
    $engineType = $sample.InstanceName -replace '^.*_engtype_', ''
    $entry.engine_types += $engineType
    $entry.engine_utilization_percent = [math]::Max(
        $entry.engine_utilization_percent,
        [double]$sample.CookedValue
    )
}
foreach ($sample in $memorySamples) {
    $match = [regex]::Match($sample.InstanceName, '^pid_(\d+)_')
    if (-not $match.Success) { continue }
    $processId = [int]$match.Groups[1].Value
    if (-not $processes.ContainsKey($processId)) {
        $processes[$processId] = [pscustomobject]@{
            pid = $processId
            engine_utilization_percent = 0.0
            engine_count = 0
            engine_types = @()
            adapter_luids = @()
            dedicated_memory_bytes = 0
            shared_memory_bytes = 0
        }
    }
    $entry = $processes[$processId]
    $adapterMatch = [regex]::Match(
        $sample.InstanceName,
        'luid_([^_]+_[^_]+)_phys_'
    )
    if ($adapterMatch.Success) {
        $adapterLuid = $adapterMatch.Groups[1].Value
        if ($entry.adapter_luids -notcontains $adapterLuid) {
            $entry.adapter_luids += $adapterLuid
        }
    }
    $bytes = [int64][math]::Max(0, [math]::Round([double]$sample.CookedValue))
    if ($sample.Path -match '\\Dedicated Usage$') {
        $entry.dedicated_memory_bytes += $bytes
    } elseif ($sample.Path -match '\\Shared Usage$') {
        $entry.shared_memory_bytes += $bytes
    }
}
[pscustomobject]@{
    available = $true
    processes = @($processes.Values)
} | ConvertTo-Json -Compress -Depth 4
"""
    try:
        return json.loads(
            run_command(["powershell.exe", "-NoProfile", "-Command", script])
        )
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        return {"available": False, "error": str(error), "processes": []}


class ProcessResourceMonitor:
    GROUPS = (
        "benchmark_runner",
        "aither_host",
        "lua_workload",
        "benchmark_child",
        "ollama",
    )
    GPU_GROUPS = (*GROUPS, "background_gpu")

    def __init__(
        self,
        interval_seconds: float = 0.5,
        gpu_interval_seconds: float = 5.0,
    ) -> None:
        self.interval_seconds = interval_seconds
        self.gpu_interval_seconds = gpu_interval_seconds
        self.samples: list[dict] = []
        self.collection_errors: set[str] = set()
        self.gpu_process_errors: set[str] = set()
        self._phase = "baseline"
        self._root_pid = os.getpid()
        self._last_cpu_by_pid: dict[int, float] = {}
        self._last_sample_at: float | None = None
        self._last_gpu_sample_at = 0.0
        self._last_gpu: dict | None = None
        self._last_gpu_processes: dict = {
            "available": False,
            "error": "No GPU process-counter sample captured",
            "processes": [],
        }
        self._stop_event = threading.Event()
        self._lock = threading.Lock()
        self._started = False
        self._thread_error: Exception | None = None
        self._thread = threading.Thread(
            target=self._sample_loop,
            name="benchmark-resource-monitor",
            daemon=True,
        )
        self._logical_processors = psutil.cpu_count(logical=True) or 1

    def start(self) -> None:
        if self._started:
            raise RuntimeError("Resource monitor has already been started")
        psutil.cpu_percent(interval=None)
        with self._lock:
            self._collect_locked(force_gpu=True)
        self._started = True
        self._thread.start()

    def set_phase(self, phase: str) -> None:
        if not self._started or self._stop_event.is_set():
            raise RuntimeError("Resource monitor is not running")
        with self._lock:
            self._collect_locked()
            self._phase = phase

    def stop(self) -> dict:
        if not self._started:
            raise RuntimeError("Resource monitor has not been started")
        self._stop_event.set()
        self._thread.join(timeout=max(10.0, self.interval_seconds * 4))
        if self._thread.is_alive():
            raise TimeoutError("Resource monitor did not stop in time")
        if self._thread_error is not None:
            raise RuntimeError("Resource monitor failed") from self._thread_error
        with self._lock:
            self._collect_locked(force_gpu=True)
        return self.summary()

    def _sample_loop(self) -> None:
        try:
            while not self._stop_event.wait(self.interval_seconds):
                with self._lock:
                    self._collect_locked()
        except Exception as error:
            self._thread_error = error
            self._stop_event.set()

    def _process_group(self, pid: int, name: str) -> str:
        normalized_name = name.lower()
        if normalized_name.startswith("ollama"):
            return "ollama"
        if pid == self._root_pid:
            return "benchmark_runner"
        if (
            "aither_embedding_host" in normalized_name
            or "aither_chat_benchmark_host" in normalized_name
        ):
            return "aither_host"
        if normalized_name.startswith("lua"):
            return "lua_workload"
        return "benchmark_child"

    def _collect_locked(self, force_gpu: bool = False) -> None:
        now = time.monotonic()
        processes: dict[int, psutil.Process] = {}
        try:
            root = psutil.Process(self._root_pid)
            processes[root.pid] = root
            for process in root.children(recursive=True):
                processes[process.pid] = process
        except (psutil.NoSuchProcess, psutil.ZombieProcess) as error:
            self.collection_errors.add(f"benchmark process tree: {error}")

        for process in psutil.process_iter(["name"]):
            try:
                name = process.info["name"] or ""
                if name.lower().startswith("ollama"):
                    processes[process.pid] = process
            except (psutil.NoSuchProcess, psutil.ZombieProcess):
                continue
            except psutil.AccessDenied as error:
                self.collection_errors.add(f"process enumeration: {error}")

        groups = {
            name: {
                "process_count": 0,
                "rss_bytes": 0,
                "private_bytes": 0,
                "private_process_count": 0,
                "cpu_seconds_delta": 0.0,
                "threads": 0,
            }
            for name in self.GROUPS
        }
        pid_to_group: dict[int, str] = {}
        pid_to_name: dict[int, str] = {}
        current_cpu_by_pid: dict[int, float] = {}
        elapsed = (
            now - self._last_sample_at if self._last_sample_at is not None else 0.0
        )

        for pid, process in processes.items():
            try:
                name = process.name()
                if name.lower().startswith("nvidia-smi"):
                    continue
                group_name = self._process_group(pid, name)
                pid_to_group[pid] = group_name
                pid_to_name[pid] = name
                memory = process.memory_info()
                try:
                    full_memory = process.memory_full_info()
                except psutil.AccessDenied as error:
                    self.collection_errors.add(
                        f"private memory for process {pid}: {error}"
                    )
                    full_memory = None
                cpu = process.cpu_times()
                thread_count = process.num_threads()
            except (psutil.NoSuchProcess, psutil.ZombieProcess):
                continue
            except psutil.AccessDenied as error:
                self.collection_errors.add(f"process {pid}: {error}")
                continue

            group = groups[group_name]
            group["process_count"] += 1
            group["rss_bytes"] += memory.rss
            private_bytes = getattr(full_memory, "uss", None)
            if private_bytes is not None:
                group["private_bytes"] += private_bytes
                group["private_process_count"] += 1
            group["threads"] += thread_count
            cpu_seconds = cpu.user + cpu.system
            previous_cpu = self._last_cpu_by_pid.get(pid, cpu_seconds)
            cpu_delta = max(0.0, cpu_seconds - previous_cpu)
            group["cpu_seconds_delta"] += cpu_delta
            current_cpu_by_pid[pid] = cpu_seconds
        self._last_cpu_by_pid = current_cpu_by_pid

        system_cpu = psutil.cpu_percent(interval=None)
        known_cpu_percent = sum(
            group["cpu_seconds_delta"] / elapsed * 100.0 / self._logical_processors
            for group in groups.values()
        ) if elapsed > 0 else 0.0
        gpu_process_sampled = (
            force_gpu or now - self._last_gpu_sample_at >= self.gpu_interval_seconds
        )
        if gpu_process_sampled:
            self._last_gpu = gpu_snapshot()
            self._last_gpu_processes = gpu_process_snapshot()
            self._last_gpu_sample_at = now
            if not self._last_gpu_processes.get("available"):
                self.gpu_process_errors.add(
                    self._last_gpu_processes.get("error", "Unknown GPU counter error")
                )

        gpu_process_records = self._last_gpu_processes.get("processes") or []
        if isinstance(gpu_process_records, dict):
            gpu_process_records = [gpu_process_records]
        gpu_process_groups: dict[str, dict] = {}
        gpu_process_rows = []
        if self._last_gpu_processes.get("available"):
            for record in gpu_process_records:
                try:
                    pid = int(record["pid"])
                    engine_utilization = float(
                        record.get("engine_utilization_percent", 0.0)
                    )
                    dedicated_bytes = int(
                        record.get("dedicated_memory_bytes", 0)
                    )
                    shared_bytes = int(record.get("shared_memory_bytes", 0))
                except (KeyError, TypeError, ValueError):
                    self.gpu_process_errors.add(
                        f"Invalid GPU process counter record: {record!r}"
                    )
                    continue
                process_name = pid_to_name.get(pid)
                if process_name is None:
                    try:
                        process_name = psutil.Process(pid).name()
                    except (
                        psutil.NoSuchProcess,
                        psutil.ZombieProcess,
                        psutil.AccessDenied,
                    ) as error:
                        self.collection_errors.add(
                            f"GPU process name for PID {pid}: {error}"
                        )
                        process_name = "unknown"
                group_name = pid_to_group.get(pid)
                if group_name is None:
                    group_name = (
                        "ollama"
                        if process_name.lower().startswith("ollama")
                        else "background_gpu"
                    )
                if (
                    engine_utilization <= 0
                    and dedicated_bytes <= 0
                    and shared_bytes <= 0
                ):
                    continue
                row = dict(record)
                row["group"] = group_name
                row["process_name"] = process_name
                gpu_process_rows.append(row)
                group = gpu_process_groups.setdefault(
                    group_name,
                    {
                        "process_count": 0,
                        "engine_utilization_percent": 0.0,
                        "dedicated_memory_bytes": 0,
                        "shared_memory_bytes": 0,
                    },
                )
                group["process_count"] += 1
                group["engine_utilization_percent"] = max(
                    group["engine_utilization_percent"],
                    engine_utilization,
                )
                group["dedicated_memory_bytes"] += dedicated_bytes
                group["shared_memory_bytes"] += shared_bytes

        sample = {
            "timestamp": datetime.datetime.now().astimezone().isoformat(),
            "phase": self._phase,
            "elapsed_seconds": elapsed,
            "system_cpu_percent": system_cpu,
            "background_cpu_percent_estimate": max(
                0.0,
                system_cpu - known_cpu_percent,
            ),
            "system_available_memory_bytes": psutil.virtual_memory().available,
            "groups": groups,
            "gpu": self._last_gpu,
            "gpu_process_sampled": gpu_process_sampled,
            "gpu_process_available": self._last_gpu_processes.get("available"),
            "gpu_process_error": self._last_gpu_processes.get("error"),
            "gpu_process_groups": gpu_process_groups,
            "gpu_processes": gpu_process_rows if gpu_process_sampled else [],
        }
        self.samples.append(sample)
        self._last_sample_at = now

    def summary(self) -> dict:
        phase_names = list(dict.fromkeys(sample["phase"] for sample in self.samples))
        phases = []
        for phase_name in phase_names:
            phase_samples = [
                sample for sample in self.samples if sample["phase"] == phase_name
            ]
            system_cpu = [
                sample["system_cpu_percent"] for sample in phase_samples
            ]
            background_cpu = [
                sample["background_cpu_percent_estimate"]
                for sample in phase_samples
            ]
            available_memory = [
                sample["system_available_memory_bytes"]
                for sample in phase_samples
            ]
            gpu_samples = [
                sample["gpu"]
                for sample in phase_samples
                if sample["gpu"] and "utilization_percent" in sample["gpu"]
            ]
            gpu_process_samples = [
                sample
                for sample in phase_samples
                if sample["gpu_process_sampled"]
                and sample["gpu_process_available"]
            ]
            phase_summary = {
                "phase": phase_name,
                "samples": len(phase_samples),
                "system_cpu_average_percent": statistics.fmean(system_cpu),
                "system_cpu_peak_percent": max(system_cpu),
                "background_cpu_peak_estimate_percent": max(background_cpu),
                "minimum_system_available_memory_bytes": min(available_memory),
                "gpu_utilization_peak_percent": _numeric_peak(
                    gpu_samples,
                    "utilization_percent",
                ),
                "gpu_memory_peak_mib": _numeric_peak(
                    gpu_samples,
                    "memory_used_mib",
                ),
                "processes": {},
                "gpu_processes": {},
            }
            for group_name in self.GROUPS:
                group_samples = [
                    sample["groups"][group_name] for sample in phase_samples
                ]
                present = [
                    sample for sample in group_samples if sample["process_count"]
                ]
                if not present:
                    continue
                phase_summary["processes"][group_name] = {
                    "peak_rss_bytes": max(item["rss_bytes"] for item in present),
                    "peak_private_bytes": max(
                        item["private_bytes"] for item in present
                    ),
                    "private_bytes_complete": all(
                        item["private_process_count"] == item["process_count"]
                        for item in present
                    ),
                    "cpu_seconds": sum(
                        item["cpu_seconds_delta"] for item in group_samples
                    ),
                    "peak_threads": max(item["threads"] for item in present),
                    "peak_process_count": max(
                        item["process_count"] for item in present
                    ),
                }
            for group_name in self.GPU_GROUPS:
                group_samples = [
                    sample["gpu_process_groups"].get(group_name)
                    for sample in gpu_process_samples
                ]
                present = [item for item in group_samples if item]
                if not present:
                    continue
                phase_summary["gpu_processes"][group_name] = {
                    "peak_engine_utilization_percent": max(
                        item["engine_utilization_percent"] for item in present
                    ),
                    "peak_dedicated_memory_bytes": max(
                        item["dedicated_memory_bytes"] for item in present
                    ),
                    "peak_shared_memory_bytes": max(
                        item["shared_memory_bytes"] for item in present
                    ),
                    "peak_process_count": max(
                        item["process_count"] for item in present
                    ),
                }
            phases.append(phase_summary)

        baseline = self.samples[0] if self.samples else None
        gpu_process_available = any(
            sample["gpu_process_sampled"] and sample["gpu_process_available"]
            for sample in self.samples
        )
        return {
            "sampling_interval_seconds": self.interval_seconds,
            "sample_count": len(self.samples),
            "gpu_process_attribution": (
                "Windows GPU Engine and GPU Process Memory counters sampled "
                "per PID. Engine utilization is the maximum engine percentage "
                "per process, not an additive device share; memory covers the "
                "adapters listed per process."
                if gpu_process_available
                else (
                    "Per-process GPU counters unavailable; use device-wide "
                    "GPU telemetry only."
                )
            ),
            "gpu_process_attribution_available": gpu_process_available,
            "baseline": (
                {
                    "system_available_memory_bytes": baseline[
                        "system_available_memory_bytes"
                    ],
                    "processes": {
                        group_name: {
                            "rss_bytes": group["rss_bytes"],
                            "private_bytes": group["private_bytes"],
                            "private_bytes_complete": (
                                group["private_process_count"]
                                == group["process_count"]
                            ),
                        }
                        for group_name, group in baseline["groups"].items()
                        if group["process_count"]
                    },
                }
                if baseline
                else None
            ),
            "phases": phases,
            "collection_errors": sorted(self.collection_errors),
            "gpu_process_errors": sorted(self.gpu_process_errors),
        }

    def csv_rows(self) -> list[dict]:
        rows = []
        for sample in self.samples:
            row = {
                "timestamp": sample["timestamp"],
                "phase": sample["phase"],
                "elapsed_seconds": sample["elapsed_seconds"],
                "system_cpu_percent": sample["system_cpu_percent"],
                "background_cpu_percent_estimate": sample[
                    "background_cpu_percent_estimate"
                ],
                "system_available_memory_bytes": sample[
                    "system_available_memory_bytes"
                ],
                "gpu_utilization_percent": (
                    sample["gpu"].get("utilization_percent")
                    if sample["gpu"]
                    else None
                ),
                "gpu_memory_used_mib": (
                    sample["gpu"].get("memory_used_mib")
                    if sample["gpu"]
                    else None
                ),
                "gpu_process_sampled": sample["gpu_process_sampled"],
                "gpu_process_attribution_available": sample[
                    "gpu_process_available"
                ],
                "gpu_process_error": sample["gpu_process_error"],
            }
            for group_name, group in sample["groups"].items():
                for metric in (
                    "process_count",
                    "rss_bytes",
                    "private_bytes",
                    "private_process_count",
                    "cpu_seconds_delta",
                    "threads",
                ):
                    row[f"{group_name}_{metric}"] = group[metric]
            rows.append(row)
        return rows

    def gpu_csv_rows(self) -> list[dict]:
        rows = []
        for sample in self.samples:
            if not sample["gpu_process_sampled"]:
                continue
            for process in sample["gpu_processes"]:
                adapter_luids = process.get("adapter_luids", [])
                if isinstance(adapter_luids, str):
                    adapter_luids = [adapter_luids]
                engine_types = process.get("engine_types", [])
                if isinstance(engine_types, str):
                    engine_types = [engine_types]
                rows.append(
                    {
                        "timestamp": sample["timestamp"],
                        "phase": sample["phase"],
                        "process_id": process["pid"],
                        "process_name": process.get("process_name", "unknown"),
                        "group": process["group"],
                        "adapter_luids": ",".join(adapter_luids),
                        "engine_types": ",".join(engine_types),
                        "engine_count": process.get("engine_count", 0),
                        "engine_utilization_percent": process.get(
                            "engine_utilization_percent"
                        ),
                        "dedicated_memory_bytes": process.get(
                            "dedicated_memory_bytes"
                        ),
                        "shared_memory_bytes": process.get("shared_memory_bytes"),
                    }
                )
        return rows


def _numeric_peak(samples: list[dict], field: str) -> float | None:
    values = []
    for sample in samples:
        try:
            values.append(float(sample[field]))
        except (TypeError, ValueError):
            continue
    return max(values) if values else None


def wait_for_gpu_idle(
    threshold_percent: float,
    stable_seconds: int,
    timeout_seconds: int,
    system_cpu_threshold_percent: float = 10.0,
) -> dict:
    started = time.monotonic()
    idle_started = None
    last_message = started
    samples = 0
    maximum_utilization = 0.0
    maximum_system_cpu = 0.0
    gpu_snapshot_due = 0.0
    snapshot = None
    psutil.cpu_percent(interval=None)
    while time.monotonic() - started < timeout_seconds:
        system_cpu = psutil.cpu_percent(interval=1.0)
        now = time.monotonic()
        maximum_system_cpu = max(maximum_system_cpu, system_cpu)
        if snapshot is None or now >= gpu_snapshot_due:
            snapshot = gpu_snapshot()
            gpu_snapshot_due = now + 2.0
        if snapshot is None or "utilization_percent" not in snapshot:
            raise RuntimeError(
                "--wait-for-gpu-idle requires a working nvidia-smi query"
            )
        try:
            utilization = float(snapshot["utilization_percent"])
        except ValueError as error:
            raise RuntimeError(
                f"Could not parse GPU utilization: {snapshot!r}"
            ) from error
        samples += 1
        maximum_utilization = max(maximum_utilization, utilization)
        if (
            utilization <= threshold_percent
            and system_cpu <= system_cpu_threshold_percent
        ):
            if idle_started is None:
                idle_started = now
            if now - idle_started >= stable_seconds:
                return {
                    "threshold_percent": threshold_percent,
                    "system_cpu_threshold_percent": system_cpu_threshold_percent,
                    "stable_seconds": stable_seconds,
                    "waited_seconds": round(now - started, 1),
                    "samples": samples,
                    "maximum_observed_utilization_percent": maximum_utilization,
                    "maximum_observed_system_cpu_percent": maximum_system_cpu,
                }
        else:
            idle_started = None

        if now - last_message >= 30:
            print(
                f"Waiting for GPU <= {threshold_percent:g}% and system CPU <= "
                f"{system_cpu_threshold_percent:g}% "
                f"({utilization:g}% GPU, {system_cpu:.1f}% CPU; "
                f"waited {now - started:.0f}s)",
                file=sys.stderr,
                flush=True,
            )
            last_message = now

    raise TimeoutError(
        f"GPU <= {threshold_percent:g}% and system CPU <= "
        f"{system_cpu_threshold_percent:g}% did not remain stable for "
        f"{stable_seconds}s within {timeout_seconds}s"
    )


def vector_signature(vector: list[float]) -> dict:
    total = 0.0
    squared_norm = 0.0
    weighted_sum = 0.0
    vector_hash = 14695981039346656037
    for index, value in enumerate(vector):
        if not math.isfinite(value):
            raise RuntimeError("Provider returned a non-finite embedding value")
        total += value
        squared_norm += value * value
        weighted_sum += (index + 1) * value
        for byte in struct.pack("<d", value):
            vector_hash ^= byte
            vector_hash = (vector_hash * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return {
        "sum": total,
        "norm": math.sqrt(squared_norm),
        "weighted_sum": weighted_sum,
        "hash": f"{vector_hash:016x}",
    }


def percentile(values: list[float], percentage: float) -> float:
    ordered = sorted(values)
    index = max(0, math.ceil(len(ordered) * percentage / 100.0) - 1)
    return ordered[index]


def summarize(rows: list[dict], samples: int) -> list[dict]:
    summaries = []
    for input_chars in sorted({row["input_chars"] for row in rows}):
        for client in ("aither_native", "langchain_ollama", "python_httpx"):
            values = [
                row["latency_us"]
                for row in rows
                if row["input_chars"] == input_chars and row["client"] == client
            ]
            if not values:
                continue
            mean_us = statistics.fmean(values)
            summaries.append(
                {
                    "input_chars": input_chars,
                    "client": client,
                    "samples": len(values),
                    "mean_us": mean_us,
                    "median_us": statistics.median(values),
                    "p95_us": percentile(values, 95),
                    "p99_us": percentile(values, 99) if samples >= 1000 else None,
                    "min_us": min(values),
                    "max_us": max(values),
                    "serial_calls_per_second": 1_000_000.0 / mean_us,
                }
            )
    return summaries
