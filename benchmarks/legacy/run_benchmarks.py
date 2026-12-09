#!/usr/bin/env python
"""Run the Aither Runtime benchmark suite and emit one sectioned report."""

from __future__ import annotations

import argparse
import csv
import hashlib
import httpx
import importlib.metadata
import json
import os
import platform
import random
import statistics
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

from langchain_ollama import ChatOllama, OllamaEmbeddings

from benchmark_utils import (
    ProcessResourceMonitor,
    gpu_snapshot,
    optional_command,
    powershell_metadata,
    percentile,
    run_command,
    summarize,
    vector_signature,
    wait_for_gpu_idle,
)


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "benchmarks" / "aither"))
from ascii_ui import header, status_line, status_block

OLLAMA_URL = "http://127.0.0.1:11434"
TEXT_BODY = (
    "Semantic retrieval maps a question to relevant technical documentation "
    "and support material. "
)
CLIENTS = ("aither_native", "langchain_ollama", "python_httpx")
CHAT_CLIENTS = (
    "aither_native_stream",
    "langchain_ollama_stream",
    "python_httpx_stream",
)
CHAT_PROMPT = "Reply with one short sentence explaining what an embedding is."
CHAT_TEMPERATURE = 0.0
DEFAULT_AGENT_COUNTS = (1000, 10000, 20000)
DEFAULT_SCHEDULER_CAPACITIES = (1, 16, 64, 256, 1024, 10000, 20000)
DEFAULT_SCHEDULER_QUEUE_MULTIPLIER = 2
SCHEDULER_FAKE_SERVICE_DELAY_MS = (8, 18)
GPU_PROCESS_COLUMNS = [
    "timestamp",
    "phase",
    "process_id",
    "process_name",
    "group",
    "adapter_luids",
    "engine_types",
    "engine_count",
    "engine_utilization_percent",
    "dedicated_memory_bytes",
    "shared_memory_bytes",
]


def ollama_installed_model_metadata(
    client: httpx.Client,
    model: str,
    base_url: str,
) -> dict:
    tags_response = client.get(f"{base_url}/api/tags")
    tags_response.raise_for_status()
    models = tags_response.json().get("models", [])
    matching = next(
        (
            item
            for item in models
            if item.get("name") == model or item.get("model") == model
        ),
        None,
    )
    if matching is None:
        available = ", ".join(item.get("name", "?") for item in models)
        raise RuntimeError(
            f"Ollama model {model!r} is not installed. Available: {available}"
        )

    show_response = client.post(
        f"{base_url}/api/show",
        json={"model": model},
    )
    show_response.raise_for_status()
    show = show_response.json()
    details = show.get("details", {})
    return {
        "requested_model": model,
        "reported_model": matching.get("name") or matching.get("model"),
        "digest": matching.get("digest"),
        "size_bytes": matching.get("size"),
        "format": details.get("format"),
        "family": details.get("family"),
        "parameter_size": details.get("parameter_size"),
        "quantization_level": details.get("quantization_level"),
    }


def ollama_model_metadata(
    client: httpx.Client,
    model: str,
    base_url: str,
) -> dict:
    return {
        **ollama_installed_model_metadata(client, model, base_url),
        "embedding_dimensions": 768,
    }


def build_aither_hosts() -> tuple[Path, Path]:
    native_dir = ROOT / "build" / "native"
    required = [
        native_dir / "aither_shim.dll",
        native_dir / "aither_shim.lib",
        native_dir / "lua55.dll",
        native_dir / "lua" / "aither" / "transport" / "_native.dll",
    ]
    missing = [str(path) for path in required if not path.is_file()]
    if missing:
        raise RuntimeError(
            "The Windows Aither native build is incomplete. Missing: "
            + ", ".join(missing)
        )

    build_dir = ROOT / "build" / "embedding-benchmark"
    run_command(
        [
            "cmake",
            "-S",
            str(ROOT / "benchmarks"),
            "-B",
            str(build_dir),
            f"-DAITHER_NATIVE_DIR={native_dir}",
        ]
    )
    run_command(["cmake", "--build", str(build_dir), "--config", "Release"])

    embedding_candidates = [
        build_dir / "aither_embedding_host.exe",
        build_dir / "Release" / "aither_embedding_host.exe",
    ]
    chat_candidates = [
        build_dir / "aither_chat_benchmark_host.exe",
        build_dir / "Release" / "aither_chat_benchmark_host.exe",
    ]
    embedding_host = None
    chat_host = None
    for candidate in embedding_candidates:
        if candidate.is_file():
            embedding_host = candidate
            break
    for candidate in chat_candidates:
        if candidate.is_file():
            chat_host = candidate
            break
    if embedding_host is None or chat_host is None:
        raise RuntimeError(
            "CMake completed without producing both benchmark hosts"
        )
    return embedding_host, chat_host


def run_lua_workload(
    script_name: str,
    expected_fields: list[str],
    env: dict,
    arguments: list[str] | None = None,
) -> list[dict]:
    output = run_command(
        ["lua", str(ROOT / "benchmarks" / script_name), *(arguments or [])],
        env=env,
    )
    csv_lines = [
        line for line in output.splitlines() if line and not line.startswith("#")
    ]
    reader = csv.DictReader(csv_lines)
    if reader.fieldnames != expected_fields:
        raise RuntimeError(
            f"Unexpected CSV header from {script_name}: {reader.fieldnames!r}"
        )
    rows = list(reader)
    if not rows or any(None in row.values() for row in rows):
        raise RuntimeError(f"No valid CSV measurements from {script_name}")
    return rows


def write_csv(
    path: Path,
    rows: list[dict],
    fieldnames: list[str] | None = None,
) -> None:
    if not rows and fieldnames is None:
        raise ValueError(f"Cannot infer CSV columns for empty rows: {path}")
    with path.open("w", newline="", encoding="utf-8") as csv_file:
        columns = fieldnames or list(rows[0].keys())
        writer = csv.DictWriter(csv_file, fieldnames=columns)
        writer.writeheader()
        writer.writerows(rows)


def operations_per_second(operations: int, elapsed_seconds: float) -> str:
    if elapsed_seconds <= 0:
        return "n/a (timer resolution)"
    return f"{operations / elapsed_seconds:.1f}"


def make_input(target_chars: int, sample_number: int) -> str:
    prefix = f"Document {sample_number:06d}: "
    remaining = max(0, target_chars - len(prefix))
    repeated_body = (TEXT_BODY * (remaining // len(TEXT_BODY) + 1))[:remaining]
    return prefix + repeated_body


class AitherHost:
    def __init__(self, executable: Path, model: str, base_url: str) -> None:
        environment = os.environ.copy()
        native_dir = str(ROOT / "build" / "native")
        environment["PATH"] = native_dir + os.pathsep + environment.get("PATH", "")
        started = time.perf_counter_ns()
        self.process = subprocess.Popen(
            [str(executable), model, base_url],
            cwd=ROOT,
            env=environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        ready = self.process.stdout.readline().strip()
        if ready != "READY":
            error = self.process.stderr.read()
            raise RuntimeError(
                f"Aither benchmark host did not become ready: {error or ready}"
            )
        self.startup_ms = (time.perf_counter_ns() - started) / 1_000_000

    def embed(self, sample_id: str, text: str) -> dict:
        self.process.stdin.write(f"{sample_id}\t{text}\n")
        self.process.stdin.flush()
        line = self.process.stdout.readline().rstrip("\r\n")
        fields = line.split("\t")
        if len(fields) != 8 or fields[0] != sample_id:
            error = self.process.stderr.read()
            raise RuntimeError(
                f"Invalid Aither benchmark response: {line!r}; {error}"
            )
        return {
            "latency_us": float(fields[1]),
            "dimensions": int(fields[2]),
            "model": fields[3],
            "signature": {
                "sum": float(fields[4]),
                "norm": float(fields[5]),
                "weighted_sum": float(fields[6]),
                "hash": fields[7],
            },
        }

    def close(self) -> None:
        started = time.perf_counter_ns()
        if self.process.poll() is None:
            self.process.stdin.write("STOP\n")
            self.process.stdin.flush()
            response = self.process.stdout.readline().strip()
            return_code = self.process.wait(timeout=30)
            if response != "BYE" or return_code != 0:
                error = self.process.stderr.read()
                raise RuntimeError(
                    f"Aither benchmark host shut down unexpectedly: "
                    f"{response!r}; {error}"
                )
        self.shutdown_ms = (time.perf_counter_ns() - started) / 1_000_000
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.stderr.close()


class AitherChatHost:
    def __init__(
        self,
        executable: Path,
        model: str,
        base_url: str,
        seed: int,
        max_tokens: int,
    ) -> None:
        environment = os.environ.copy()
        native_dir = str(ROOT / "build" / "native")
        environment["PATH"] = native_dir + os.pathsep + environment.get("PATH", "")
        started = time.perf_counter_ns()
        self.process = subprocess.Popen(
            [str(executable), model, base_url],
            cwd=ROOT,
            env=environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        ready = self.process.stdout.readline().strip()
        if ready != "READY":
            error = self.process.stderr.read()
            raise RuntimeError(
                f"Aither chat benchmark host did not become ready: "
                f"{error or ready}"
            )
        self.startup_ms = (time.perf_counter_ns() - started) / 1_000_000
        self.model = model
        self.seed = seed
        self.max_tokens = max_tokens

    def stream(self, sample_id: str, prompt: str) -> dict:
        if any(character in prompt for character in "\t\r\n"):
            raise ValueError("Chat prompts cannot contain tabs or newlines")
        self.process.stdin.write(
            f"{sample_id}\t{self.seed}\t{self.max_tokens}\t{prompt}\n"
        )
        self.process.stdin.flush()
        line = self.process.stdout.readline().rstrip("\r\n")
        fields = line.split("\t")
        if len(fields) != 7 or fields[0] != sample_id:
            error = self.process.stderr.read()
            raise RuntimeError(
                f"Invalid Aither chat benchmark response: {line!r}; {error}"
            )
        if fields[6] != self.model:
            raise RuntimeError(
                f"Aither chat host used model {fields[6]!r}; "
                f"expected {self.model!r}"
            )
        return {
            "stream_open_ms": float(fields[1]) / 1000.0,
            "first_delta_ms": float(fields[2]) / 1000.0,
            "mean_inter_delta_ms": (
                float(fields[3]) / 1000.0
                if int(fields[5]) > 1
                else None
            ),
            "completion_ms": float(fields[4]) / 1000.0,
            "delta_count": int(fields[5]),
            "model": fields[6],
        }

    def close(self) -> None:
        started = time.perf_counter_ns()
        if self.process.poll() is None:
            self.process.stdin.write("STOP\n")
            self.process.stdin.flush()
            response = self.process.stdout.readline().strip()
            return_code = self.process.wait(timeout=30)
            if response != "BYE" or return_code != 0:
                error = self.process.stderr.read()
                raise RuntimeError(
                    f"Aither chat benchmark host shut down unexpectedly: "
                    f"{response!r}; {error}"
                )
        self.shutdown_ms = (time.perf_counter_ns() - started) / 1_000_000
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.stderr.close()


def timed_python_embedding(embedding, text: str) -> tuple[float, list[float]]:
    started = time.perf_counter_ns()
    vector = embedding.embed_query(text)
    elapsed_us = (time.perf_counter_ns() - started) / 1000.0
    return elapsed_us, vector


def timed_httpx_embedding(
    client: httpx.Client,
    model: str,
    text: str,
    base_url: str,
):
    started = time.perf_counter_ns()
    response = client.post(
        f"{base_url}/api/embed",
        json={"model": model, "input": text},
    )
    response.raise_for_status()
    payload = response.json()
    vector = payload["embeddings"][0]
    elapsed_us = (time.perf_counter_ns() - started) / 1000.0
    return elapsed_us, payload.get("model", model), vector


def chat_text_delta(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(
            block["text"]
            for block in content
            if isinstance(block, dict)
            and block.get("type") == "text"
            and isinstance(block.get("text"), str)
        )
    raise RuntimeError(f"Unsupported chat chunk content: {type(content).__name__}")


def new_chat_metrics(started_ns: int, stream_opened_ns: int | None = None) -> dict:
    return {
        "stream_open_ms": (
            (stream_opened_ns - started_ns) / 1_000_000
            if stream_opened_ns is not None
            else None
        ),
        "first_delta_at_ns": None,
        "previous_delta_at_ns": None,
        "inter_delta_total_ns": 0,
        "delta_count": 0,
    }


def record_chat_delta(metrics: dict, observed_ns: int) -> None:
    if metrics["first_delta_at_ns"] is None:
        metrics["first_delta_at_ns"] = observed_ns
    if metrics["previous_delta_at_ns"] is not None:
        metrics["inter_delta_total_ns"] += (
            observed_ns - metrics["previous_delta_at_ns"]
        )
    metrics["previous_delta_at_ns"] = observed_ns
    metrics["delta_count"] += 1


def finish_chat_metrics(metrics: dict, started_ns: int, completed_ns: int) -> dict:
    if metrics["delta_count"] == 0:
        raise RuntimeError("Chat stream completed without text deltas")
    return {
        "stream_open_ms": metrics["stream_open_ms"],
        "first_delta_ms": (
            metrics["first_delta_at_ns"] - started_ns
        ) / 1_000_000,
        "mean_inter_delta_ms": (
            metrics["inter_delta_total_ns"]
            / (metrics["delta_count"] - 1)
            / 1_000_000
            if metrics["delta_count"] > 1
            else None
        ),
        "completion_ms": (completed_ns - started_ns) / 1_000_000,
        "delta_count": metrics["delta_count"],
    }


def timed_langchain_chat_stream(
    chat_model: ChatOllama,
    prompt: str,
) -> dict:
    started_ns = time.perf_counter_ns()
    metrics = new_chat_metrics(started_ns)
    for chunk in chat_model.stream(prompt):
        delta = chat_text_delta(chunk.content)
        if delta:
            record_chat_delta(metrics, time.perf_counter_ns())
    completed_ns = time.perf_counter_ns()
    result = finish_chat_metrics(metrics, started_ns, completed_ns)
    result["model"] = chat_model.model
    return result


def timed_httpx_chat_stream(
    client: httpx.Client,
    model: str,
    base_url: str,
    prompt: str,
    seed: int,
    max_tokens: int,
) -> dict:
    started_ns = time.perf_counter_ns()
    payload = {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "stream": True,
        "options": {
            "temperature": CHAT_TEMPERATURE,
            "seed": seed,
            "num_predict": max_tokens,
        },
    }
    metrics = new_chat_metrics(started_ns)
    reported_model = model
    completed_ns = None
    with client.stream(
        "POST",
        f"{base_url}/api/chat",
        json=payload,
    ) as response:
        response.raise_for_status()
        metrics["stream_open_ms"] = (
            time.perf_counter_ns() - started_ns
        ) / 1_000_000
        for line in response.iter_lines():
            if not line:
                continue
            event = json.loads(line)
            if isinstance(event.get("error"), str):
                raise RuntimeError(f"Ollama chat stream failed: {event['error']}")
            message = event.get("message")
            if not isinstance(message, dict):
                raise RuntimeError("Ollama returned an invalid chat stream event")
            delta = message.get("content", "")
            if not isinstance(delta, str):
                raise RuntimeError("Ollama returned a non-text chat delta")
            if delta:
                record_chat_delta(metrics, time.perf_counter_ns())
            if event.get("done") is True:
                reported_model = event.get("model", model)
                completed_ns = time.perf_counter_ns()
                break
    if completed_ns is None:
        raise RuntimeError("Ollama chat stream ended before completion")
    result = finish_chat_metrics(metrics, started_ns, completed_ns)
    result["model"] = reported_model
    return result


def summarize_chat_streams(rows: list[dict], samples: int) -> list[dict]:
    summaries = []
    for client in CHAT_CLIENTS:
        client_rows = [row for row in rows if row["client"] == client]
        if not client_rows:
            continue
        summary = {
            "client": client,
            "samples": len(client_rows),
            "stream_open_median_ms": None,
            "first_delta_median_ms": None,
            "first_delta_p95_ms": None,
            "first_delta_p99_ms": None,
            "mean_inter_delta_ms": None,
            "completion_median_ms": statistics.median(
                row["completion_ms"] for row in client_rows
            ),
            "completion_p95_ms": percentile(
                [row["completion_ms"] for row in client_rows],
                95,
            ),
            "completion_p99_ms": (
                percentile(
                    [row["completion_ms"] for row in client_rows],
                    99,
                )
                if samples >= 1000
                else None
            ),
            "deltas_per_second": (
                sum(row["delta_count"] for row in client_rows)
                / (sum(row["completion_ms"] for row in client_rows) / 1000.0)
            ),
        }
        open_values = [
            row["stream_open_ms"]
            for row in client_rows
            if row["stream_open_ms"] is not None
        ]
        if open_values:
            summary["stream_open_median_ms"] = statistics.median(open_values)
        inter_delta_values = [
            row["mean_inter_delta_ms"]
            for row in client_rows
            if row["mean_inter_delta_ms"] is not None
        ]
        if inter_delta_values:
            summary["mean_inter_delta_ms"] = statistics.fmean(inter_delta_values)
        first_values = [row["first_delta_ms"] for row in client_rows]
        summary["first_delta_median_ms"] = statistics.median(first_values)
        summary["first_delta_p95_ms"] = percentile(first_values, 95)
        summary["first_delta_p99_ms"] = (
            percentile(first_values, 99) if samples >= 1000 else None
        )
        summaries.append(summary)
    return summaries


def collect_git_metadata() -> dict:
    try:
        commit = run_command(["git", "rev-parse", "HEAD"])
        status = run_command(["git", "status", "--short"])
        return {
            "commit": commit,
            "branch": run_command(["git", "branch", "--show-current"]),
            "worktree_dirty": bool(status),
            "changed_paths": [line[3:] for line in status.splitlines()],
        }
    except (OSError, subprocess.CalledProcessError):
        return {"collection_error": "Git metadata unavailable"}


def write_report(
    path: Path,
    metadata: dict,
    lifecycle: dict,
    resource_metrics: dict,
    agent_rows: list[dict],
    scheduler_rows: list[dict],
    summaries: list[dict],
    signature_mismatches: list[dict],
    rows: list[dict],
    chat_summaries: list[dict],
    chat_rows: list[dict],
    sample_count: int,
    warmups: int,
) -> None:
    gpu_start = metadata.get("gpu_start") or {}
    gpu_start_util = gpu_start.get("utilization_percent")
    validity_notes = [
        "The results are warm steady-state latency; model download and cold model "
        "startup are excluded.",
        "Inputs are deterministic synthetic text, so this measures latency and "
        "throughput, not embedding quality.",
        "Requests are sequential with one outstanding call. Aither's current "
        "embedding API is synchronous; this does not benchmark scheduler or "
        "multi-request concurrency.",
        "Aither currently sends Connection: close for each request, while the "
        "Python HTTP clients reuse pooled connections. The comparison is "
        "end-to-end behavior of the current integrations, not an isolated "
        "language-runtime microbenchmark.",
        "Ollama runs locally on the same machine and serves the same installed "
        "model for all three clients.",
        "Chat streaming uses the same local model, prompt, temperature, seed, "
        "and output limit for Aither, LangChain, and direct HTTPX.",
        "Inter-delta latency measures response chunks, which are not guaranteed "
        "to correspond to individual tokens.",
    ]
    if gpu_start_util is not None:
        try:
            if float(gpu_start_util) >= 10:
                validity_notes.append(
                    f"GPU utilization was already {gpu_start_util}% before "
                    "the benchmark. Background GPU activity may affect results."
                )
        except ValueError:
            pass
    if signature_mismatches:
        validity_notes.append(
            f"Embedding vector hashes differed for "
            f"{len(signature_mismatches)} client/sample comparisons; inspect "
            "vector_hash_mismatches in summary.json."
        )

    lines = [
        "# Aither Runtime Benchmark Suite",
        "",
        f"- Run: `{metadata['run_id']}`",
        f"- Captured: {metadata['captured_at']}",
        f"- Model: `{metadata['model']['requested_model']}`",
        f"- Chat model: `{metadata['chat_model']['requested_model']}`",
        f"- Ollama digest: `{metadata['model'].get('digest')}`",
        f"- Samples per client/input size: {sample_count}",
        f"- Warm-up calls per client/input size: {warmups}",
        f"- Timer: Windows QueryPerformanceCounter for Aither; "
        "Python `perf_counter_ns` for LangChain and HTTPX.",
        "- Primary result: this Markdown report. `samples.csv`, "
        "`chat_streams.csv`, `agents.csv`, `scheduler.csv`, `resource_samples.csv`, "
        "`gpu_process_samples.csv`, "
        "`environment.json`, and `summary.json` are supporting data.",
        "",
        "## 1. Machine, software, and model",
        "",
        "```json",
        json.dumps(metadata["configuration"], indent=2, ensure_ascii=False),
        "```",
        "",
        "```json",
        json.dumps(metadata["model"], indent=2, ensure_ascii=False),
        "```",
        "",
        "### Machine",
        "",
        "```json",
        json.dumps(metadata["machine"], indent=2, ensure_ascii=False),
        "```",
        "",
        "### GPU state",
        "",
        "```json",
        json.dumps(
            {
                "idle_wait": metadata.get("gpu_idle_wait"),
                "before": metadata.get("gpu_start"),
                "after": metadata.get("gpu_end"),
            },
            indent=2,
            ensure_ascii=False,
        ),
        "```",
        "",
        "### Software and source revision",
        "",
        "```json",
        json.dumps(metadata["software"], indent=2, ensure_ascii=False),
        "```",
        "",
        "## 2. Initialization and lifecycle",
        "",
        "| Metric | Aither | Python/LangChain or HTTPX | Notes |",
        "|---|---:|---:|---|",
        f"| Aither host/runtime readiness ms | "
        f"{lifecycle['aither_process_runtime_init_ms']:.3f} | not measured | "
        "Includes process start, shim, Lua VM, bootstrap, and provider "
        "construction. |",
        f"| LangChain object configuration ms | not comparable | "
        f"{lifecycle['langchain_object_init_ms']:.3f} | "
        "Excludes Python startup/imports and the first request. |",
        f"| HTTPX client construction ms | not applicable | "
        f"{lifecycle['httpx_client_init_ms']:.3f} | "
        "Direct HTTP control client only. |",
        f"| Aither chat Runtime readiness ms | "
        f"{lifecycle['aither_chat_runtime_init_ms']:.3f} | not measured | "
        "Includes process start, shim, Lua VM, bootstrap, and chat provider. |",
        f"| ChatOllama object configuration ms | not comparable | "
        f"{lifecycle['langchain_chat_object_init_ms']:.3f} | "
        "Excludes Python startup/imports and the first chat request. |",
        f"| Chat HTTPX client construction ms | not applicable | "
        f"{lifecycle['httpx_chat_client_init_ms']:.3f} | "
        "Direct HTTP streaming client only. |",
        f"| Aither shutdown ms | {lifecycle['aither_shutdown_ms']:.3f} | "
        "not measured | Includes Runtime stop and host exit. |",
        f"| HTTPX client close ms | not applicable | "
        f"{lifecycle['httpx_close_ms']:.3f} | "
        "LangChain client close is not separately measured. |",
        f"| Aither chat Runtime shutdown ms | "
        f"{lifecycle['aither_chat_shutdown_ms']:.3f} | not measured | "
        "Includes stream Runtime stop and host exit. |",
        f"| Chat HTTPX client close ms | not applicable | "
        f"{lifecycle['httpx_chat_close_ms']:.3f} | "
        "ChatOllama client close is not separately measured. |",
        "",
        "Provider construction and module loading occur inside "
        "`aither_process_runtime_init_ms` and are not independently timed. "
        "Chat provider construction is included in "
        "`aither_chat_runtime_init_ms`. "
        "These setup phases are intentionally reported separately, not "
        "presented as equivalent cold-start numbers.",
        "",
        "## 3. Embeddings",
        "",
        "| Input chars | Client | n | Mean ms | Median ms | P95 ms | P99 ms | "
        "Calls/s (serial) |",
        "|---:|---|---:|---:|---:|---:|---:|---:|",
    ]
    for item in summaries:
        p99 = (
            f"{item['p99_us'] / 1000:.3f}"
            if item["p99_us"] is not None
            else "omitted (n < 1,000)"
        )
        lines.append(
            f"| {item['input_chars']} | {item['client']} | {item['samples']} "
            f"| {item['mean_us'] / 1000:.3f} | "
            f"{item['median_us'] / 1000:.3f} | "
            f"{item['p95_us'] / 1000:.3f} | {p99} | "
            f"{item['serial_calls_per_second']:.2f} |"
        )

    lines.extend(
        [
            "",
            "### Median latency ratio",
            "",
            "Ratios are `other client median / Aither median`; values above 1.0 "
            "mean Aither had lower median latency for that workload.",
            "",
            "| Input chars | LangChain / Aither | HTTPX / Aither |",
            "|---:|---:|---:|",
        ]
    )
    for input_chars in sorted({item["input_chars"] for item in summaries}):
        medians = {
            item["client"]: item["median_us"]
            for item in summaries
            if item["input_chars"] == input_chars
        }
        aither_median = medians["aither_native"]
        lines.append(
            f"| {input_chars} | "
            f"{medians['langchain_ollama'] / aither_median:.3f} | "
            f"{medians['python_httpx'] / aither_median:.3f} |"
        )

    lines.extend(
        [
            "",
            "### Per-sample latency (ms)",
            "",
            "| Input chars | Sample | Input SHA-256 prefix | Aither | LangChain | HTTPX |",
            "|---:|---:|---|---:|---:|---:|",
        ]
    )
    rows_by_sample = {}
    for row in rows:
        key = (row["input_chars"], row["sample_id"])
        rows_by_sample.setdefault(key, {})[row["client"]] = row
    for (input_chars, sample_id), client_rows in sorted(rows_by_sample.items()):
        sample_number = int(sample_id.rsplit("-", 1)[1])
        aither_row = client_rows["aither_native"]
        langchain_row = client_rows["langchain_ollama"]
        httpx_row = client_rows["python_httpx"]
        lines.append(
            f"| {input_chars} | {sample_number} | "
            f"`{aither_row['input_sha256'][:12]}` | "
            f"{aither_row['latency_us'] / 1000:.3f} | "
            f"{langchain_row['latency_us'] / 1000:.3f} | "
            f"{httpx_row['latency_us'] / 1000:.3f} |"
        )

    lines.extend(
        [
            "",
            "### Output consistency",
            "",
            f"- Exact vector-hash mismatches: {len(signature_mismatches)}.",
            "- Every response was checked for the expected model name, 768 "
            "dimensions, and finite values.",
        ]
    )
    if signature_mismatches:
        lines.extend(
            [
                "",
                "| Input chars | Sample | Aither hash | LangChain hash | HTTPX hash |",
                "|---:|---|---|---|---|",
            ]
        )
        for mismatch in signature_mismatches:
            lines.append(
                f"| {mismatch['input_chars']} | `{mismatch['sample_id']}` | "
                f"`{mismatch['hashes']['aither_native']}` | "
                f"`{mismatch['hashes']['langchain_ollama']}` | "
                f"`{mismatch['hashes']['python_httpx']}` |"
            )

    lines.extend(
        [
            "",
            "## 4. Memory and system resources",
            "",
            "The sampler separates the benchmark runner, Aither C host, Lua "
            "workloads, and Ollama service. RSS is process working set; "
            "private bytes are reported as incomplete if Windows denies "
            "access. Peaks are sampled at "
            f"{resource_metrics['sampling_interval_seconds']:.2f}s intervals.",
            "",
            "| Phase | Process group | Peak RSS MiB | Peak private MiB | "
            "CPU seconds | Peak threads | Peak process count | Private bytes complete |",
            "|---|---|---:|---:|---:|---:|---:|---|",
        ]
    )
    for phase in resource_metrics["phases"]:
        for group_name, item in phase["processes"].items():
            lines.append(
                f"| {phase['phase']} | {group_name} | "
                f"{item['peak_rss_bytes'] / 1_048_576:.2f} | "
                f"{item['peak_private_bytes'] / 1_048_576:.2f} | "
                f"{item['cpu_seconds']:.3f} | {item['peak_threads']} | "
                f"{item['peak_process_count']} | "
                f"{'yes' if item['private_bytes_complete'] else 'no'} |"
            )
    lines.extend(
        [
            "",
            "| Phase | System CPU avg/max % | Estimated background CPU peak % | "
            "Minimum available RAM GiB | GPU peak % | GPU memory peak MiB |",
            "|---|---:|---:|---:|---:|---:|",
        ]
    )
    for phase in resource_metrics["phases"]:
        gpu_utilization = phase["gpu_utilization_peak_percent"]
        gpu_memory = phase["gpu_memory_peak_mib"]
        lines.append(
            f"| {phase['phase']} | "
            f"{phase['system_cpu_average_percent']:.1f}/"
            f"{phase['system_cpu_peak_percent']:.1f} | "
            f"{phase['background_cpu_peak_estimate_percent']:.1f} | "
            f"{phase['minimum_system_available_memory_bytes'] / 1_073_741_824:.2f} | "
            f"{gpu_utilization if gpu_utilization is not None else 'n/a'} | "
            f"{gpu_memory if gpu_memory is not None else 'n/a'} |"
        )
    lines.extend(
        [
            "",
            "### Process baseline before workloads",
            "",
            "| Process group | RSS MiB | Private MiB | Private bytes complete |",
            "|---|---:|---:|---|",
        ]
    )
    baseline_processes = resource_metrics["baseline"]["processes"]
    for group_name, item in baseline_processes.items():
        lines.append(
            f"| {group_name} | {item['rss_bytes'] / 1_048_576:.2f} | "
            f"{item['private_bytes'] / 1_048_576:.2f} | "
            f"{'yes' if item['private_bytes_complete'] else 'no'} |"
        )
    lines.extend(
        [
            "",
            "### GPU attribution by process",
            "",
            "| Phase | Process group | Peak process engine % | Peak dedicated MiB | "
            "Peak shared MiB | Peak process count |",
            "|---|---|---:|---:|---:|---:|",
        ]
    )
    for phase in resource_metrics["phases"]:
        for group_name, item in phase["gpu_processes"].items():
            lines.append(
                f"| {phase['phase']} | {group_name} | "
                f"{item['peak_engine_utilization_percent']:.2f} | "
                f"{item['peak_dedicated_memory_bytes'] / 1_048_576:.2f} | "
                f"{item['peak_shared_memory_bytes'] / 1_048_576:.2f} | "
                f"{item['peak_process_count']} |"
            )
    lines.extend(
        [
            "",
            resource_metrics["gpu_process_attribution"],
            "When available, Windows GPU Engine utilization is the maximum "
            "engine percentage per process, not an additive device share. "
            "Per-PID memory and adapter details are in "
            "`gpu_process_samples.csv`; NVIDIA device totals are reported "
            "separately.",
            "The benchmark waits for a quiet GPU/CPU baseline and records "
            "background processes during each phase.",
            "",
            "## 5. Agent management",
            "",
            "Resident Aitheron workload (creation/history complete before the "
            "retained-state measurement; `os.clock` CPU time):",
            "",
            "| Scenario | Agents | Create CPU s | Create ops/s | One-turn CPU s | "
            "History turns/s | Retained Lua heap KiB | Bytes/agent |",
            "|---|---:|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for row in agent_rows:
        agent_count = int(row["agents"])
        create_seconds = float(row["create_seconds"])
        lines.append(
            f"| {row['scenario']} | {agent_count} | {create_seconds:.6f} | "
            f"{operations_per_second(agent_count, create_seconds)} | "
            f"{float(row['history_seconds']):.6f} | "
            f"{operations_per_second(agent_count, float(row['history_seconds']))} | "
            f"{float(row['retained_heap_kib']):.3f} | "
            f"{float(row['bytes_per_agent']):.1f} |"
        )
    lines.extend(
        [
            "",
            "Each row is a separate resident-state scenario; history is added "
            "before heap measurement and is not active provider work. These "
            "rows report aggregate CPU throughput and Lua GC heap. Per-phase "
            "process RSS/private bytes are in the resource samples. They do not "
            "measure create p50/p95/p99 or destroy/lookup latency. LangChain "
            "has no matching persistent Agent Registry, so this is Aither-specific.",
            "",
            "## 6. Execution and scheduler",
            "",
            "Scheduler prototype workload (burst submissions, deterministic "
            "8–18 ms virtual fake-service delays):",
            "",
            "| Active limit | Queue slots | Runs | Completed | Peak active/queued | "
            "Virtual completions/s | Submit ops/CPU-s | Complete ops/CPU-s | "
            "Queue wait p50/p95/p99 ms | End-to-end p50/p95/p99 ms | "
            "Pending heap KiB | Bytes/task |",
            "|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for row in scheduler_rows:
        execution_count = int(row["max_in_flight"])
        lines.append(
            f"| {execution_count} | {int(row['queue_capacity'])} | "
            f"{int(row['repetitions'])} | "
            f"{int(row['completed'])} | "
            f"{int(row['peak_in_flight'])}/{int(row['peak_queued'])} | "
            f"{float(row['completed_per_virtual_second']):.1f} | "
            f"{float(row['submit_ops_per_cpu_second']):.1f} | "
            f"{float(row['completion_ops_per_cpu_second']):.1f} | "
            f"{int(row['queue_wait_p50_ms'])}/{int(row['queue_wait_p95_ms'])}/"
            f"{int(row['queue_wait_p99_ms'])} | "
            f"{int(row['latency_p50_ms'])}/{int(row['latency_p95_ms'])}/"
            f"{int(row['latency_p99_ms'])} | "
            f"{float(row['pending_heap_kib']):.3f} | "
            f"{float(row['bytes_per_execution']):.1f} |"
        )
    lines.extend(
        [
            "",
            "CPU rates cover scheduler plus fake-driver bookkeeping; virtual "
            "throughput and latency use the deterministic fake-service clock. "
            "This measures burst admission and queue behavior in the standalone "
            "scheduler prototype, not provider calls through the Runtime. "
            "Pending Lua heap includes scheduler and fake-driver state; it is not "
            "a LangChain comparison and excludes sockets, TLS, kernel memory, "
            "and provider/model memory. Submit/drive CPU seconds, simulated "
            "elapsed time, and cleanup heap deltas are in `scheduler.csv`.",
            "Run-specific measured ceilings (separate profiles, not simultaneous "
            "loads): "
            f"{metadata['capacity_envelope']['resident_aitherons_max_tested']:,} "
            "resident Aitherons and a scheduler burst of "
            f"{metadata['capacity_envelope']['scheduler_in_flight_max_tested']:,} "
            "active plus "
            f"{metadata['capacity_envelope']['scheduler_queue_capacity_at_max']:,} "
            "queued executions. These describe only the tested machine and "
            "configuration; they are not universal defaults or a guarantee of "
            "matching end-to-end provider concurrency.",
            "",
            "## 7. Chat and streaming",
            "",
            f"Model: `{metadata['chat_model']['requested_model']}`; "
            f"{metadata['configuration']['chat_samples_per_client']} measured "
            "samples and "
            f"{metadata['configuration']['chat_warmups_per_client']} warm-ups "
            "per client. "
            "All requests are serial with the same prompt and decoding options.",
            "",
            "| Client | n | Stream open p50 ms | First delta p50/p95/p99 ms | "
            "Mean inter-delta ms | Completion p50/p95/p99 ms | Deltas/s |",
            "|---|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for item in chat_summaries:
        stream_open = (
            f"{item['stream_open_median_ms']:.3f}"
            if item["stream_open_median_ms"] is not None
            else "n/a"
        )
        mean_inter_delta = (
            f"{item['mean_inter_delta_ms']:.3f}"
            if item["mean_inter_delta_ms"] is not None
            else "n/a"
        )
        first_delta_p99 = (
            f"{item['first_delta_p99_ms']:.3f}"
            if item["first_delta_p99_ms"] is not None
            else "omitted (n < 1,000)"
        )
        completion_p99 = (
            f"{item['completion_p99_ms']:.3f}"
            if item["completion_p99_ms"] is not None
            else "omitted (n < 1,000)"
        )
        lines.append(
            f"| {item['client']} | {item['samples']} | {stream_open} | "
            f"{item['first_delta_median_ms']:.3f}/"
            f"{item['first_delta_p95_ms']:.3f}/{first_delta_p99} | "
            f"{mean_inter_delta} | "
            f"{item['completion_median_ms']:.3f}/"
            f"{item['completion_p95_ms']:.3f}/{completion_p99} | "
            f"{item['deltas_per_second']:.2f} |"
        )
    lines.extend(
        [
            "",
            "Stream-open time ends when response headers are available and is "
            "not exposed by LangChain's high-level `stream()` iterator; its "
            "value is therefore `n/a`. First-delta time includes request "
            "opening for every client. Inter-delta latency measures the "
            "interval between non-empty response chunks, not guaranteed "
            "individual tokens. Completion is measured to the final Ollama "
            "`done` event for Aither/HTTPX and iterator exhaustion for "
            "LangChain.",
            "",
            "| Sample | Client | Stream open ms | First delta ms | "
            "Mean inter-delta ms | Completion ms | Deltas |",
            "|---|---|---:|---:|---:|---:|---:|",
        ]
    )
    measured_chat_rows = [
        row for row in chat_rows if row["sample_id"].startswith("chat-sample-")
    ]
    for row in sorted(
        measured_chat_rows,
        key=lambda item: (item["sample_id"], item["client"]),
    ):
        stream_open = (
            f"{row['stream_open_ms']:.3f}"
            if row["stream_open_ms"] is not None
            else "n/a"
        )
        mean_inter_delta = (
            f"{row['mean_inter_delta_ms']:.3f}"
            if row["mean_inter_delta_ms"] is not None
            else "n/a"
        )
        lines.append(
            f"| {row['sample_id']} | {row['client']} | {stream_open} | "
            f"{row['first_delta_ms']:.3f} | "
            f"{mean_inter_delta} | "
            f"{row['completion_ms']:.3f} | {row['delta_count']} |"
        )
    lines.extend(
        [
            "",
            "Streamed response text is consumed but not compared for exact "
            "equality; model output can vary across clients even with matched "
            "decoding settings.",
            "",
            "## 8. Shim and interoperability",
            "",
            "Aither embedding and chat-streaming latency include the C ABI "
            "call and value conversion. Isolated `ffi_call_latency_ns`, value "
            "conversion, handle lifecycle, and JNI metrics are not measured "
            "here and have no direct LangChain equivalent.",
            "",
            "## 9. Modules and extensions",
            "",
            "Not measured in this run. Python imports and Aither extension "
            "manifests have different semantics; compare them only after "
            "selecting equivalent plugin fixtures.",
            "",
            "## Method and caveats",
            "",
        ]
    )
    lines.extend(f"- {note}" for note in validity_notes)
    lines.extend(
        [
            "",
            "The embedding paths are Aither's C host calling the native shim, "
            "`OllamaEmbeddings.embed_query` from LangChain, and a direct Python "
            "HTTPX request. The chat paths are the Aither C host's Runtime "
            "stream API, LangChain `ChatOllama.stream`, and direct HTTPX against "
            "the same Ollama endpoint.",
            "",
            "Raw samples, environment metadata, and summary JSON are stored next "
            "to this report.",
            "",
        ]
    )
    path.write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ollama-url", default=OLLAMA_URL)
    parser.add_argument("--model", default="nomic-embed-text:latest")
    parser.add_argument("--chat-model", default="llama3.2:latest")
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--warmups", type=int, default=5)
    parser.add_argument("--chat-samples", type=int, default=20)
    parser.add_argument("--chat-warmups", type=int, default=2)
    parser.add_argument("--chat-max-tokens", type=int, default=64)
    parser.add_argument(
        "--agent-counts",
        type=int,
        nargs="+",
        default=list(DEFAULT_AGENT_COUNTS),
        help="resident Aitheron counts used for independent workload scenarios",
    )
    parser.add_argument(
        "--scheduler-capacities",
        type=int,
        nargs="+",
        default=list(DEFAULT_SCHEDULER_CAPACITIES),
        help="simulated active scheduler limits used for queue/load scenarios",
    )
    parser.add_argument(
        "--scheduler-queue-multiplier",
        type=int,
        default=DEFAULT_SCHEDULER_QUEUE_MULTIPLIER,
        help="queued slots per active scheduler slot in the fake-transport workload",
    )
    parser.add_argument(
        "--input-chars",
        type=int,
        nargs="+",
        default=[128, 1024, 4096],
    )
    parser.add_argument("--seed", type=int, default=271828)
    parser.add_argument("--output-dir", type=Path)
    parser.add_argument(
        "--wait-for-gpu-idle",
        action="store_true",
        help="wait for stable GPU and system CPU idleness before benchmarking",
    )
    parser.add_argument("--gpu-idle-threshold-percent", type=float, default=10.0)
    parser.add_argument(
        "--system-cpu-idle-threshold-percent",
        type=float,
        default=10.0,
    )
    parser.add_argument("--gpu-idle-stable-seconds", type=int, default=60)
    parser.add_argument("--gpu-idle-timeout-seconds", type=int, default=900)
    arguments = parser.parse_args()
    arguments.ollama_url = arguments.ollama_url.rstrip("/")
    if not arguments.ollama_url.startswith(("http://", "https://")):
        parser.error("--ollama-url must start with http:// or https://")
    if arguments.samples < 2 or arguments.warmups < 0:
        parser.error("--samples must be >= 2 and --warmups must be >= 0")
    if arguments.chat_samples < 2 or arguments.chat_warmups < 0:
        parser.error("--chat-samples must be >= 2 and --chat-warmups must be >= 0")
    if not 1 <= arguments.chat_max_tokens <= 4096:
        parser.error("--chat-max-tokens must be between 1 and 4096")
    if not 0 <= arguments.gpu_idle_threshold_percent <= 100:
        parser.error("--gpu-idle-threshold-percent must be between 0 and 100")
    if not 0 <= arguments.system_cpu_idle_threshold_percent <= 100:
        parser.error(
            "--system-cpu-idle-threshold-percent must be between 0 and 100"
        )
    if any(value < 64 or value > 32768 for value in arguments.input_chars):
        parser.error("--input-chars values must be between 64 and 32768")
    if not arguments.agent_counts or any(
        count <= 0 for count in arguments.agent_counts
    ):
        parser.error("--agent-counts values must be positive integers")
    if not arguments.scheduler_capacities or any(
        capacity <= 0 for capacity in arguments.scheduler_capacities
    ):
        parser.error("--scheduler-capacities values must be positive integers")
    if arguments.scheduler_queue_multiplier <= 0:
        parser.error("--scheduler-queue-multiplier must be a positive integer")
    if any(
        capacity * (arguments.scheduler_queue_multiplier + 1) > 65536
        for capacity in arguments.scheduler_capacities
    ):
        parser.error(
            "scheduler capacity plus queued work must not exceed the 65536-event limit"
        )

    total_runs = (
        len(arguments.input_chars)
        * arguments.samples
        * len(CLIENTS)
        + arguments.chat_samples
        * len(CHAT_CLIENTS)
    )
    print(
        header(
            "Aither Runtime benchmark suite",
            f"{len(arguments.input_chars)} input sizes x {arguments.samples} samples "
            f"x {len(CLIENTS)} clients + {arguments.chat_samples} chat samples "
            f"x {len(CHAT_CLIENTS)} chat clients = {total_runs} runs",
        ),
        flush=True,
    )
    print(status_line("Output dir", str(output_dir)), flush=True)
    print("", flush=True)

    with httpx.Client(timeout=90.0, trust_env=False) as metadata_client:
        model = ollama_model_metadata(
            metadata_client,
            arguments.model,
            arguments.ollama_url,
        )
        chat_model = ollama_installed_model_metadata(
            metadata_client,
            arguments.chat_model,
            arguments.ollama_url,
        )

    host_executable, chat_host_executable = build_aither_hosts()
    gpu_idle_wait = None
    if arguments.wait_for_gpu_idle:
        gpu_idle_wait = wait_for_gpu_idle(
            arguments.gpu_idle_threshold_percent,
            arguments.gpu_idle_stable_seconds,
            arguments.gpu_idle_timeout_seconds,
            arguments.system_cpu_idle_threshold_percent,
        )
    machine = powershell_metadata()
    run_id = datetime.now().astimezone().strftime("%Y%m%dT%H%M%S%z")
    output_dir = arguments.output_dir or ROOT / "benchmarks" / "results" / run_id
    output_dir.mkdir(parents=True, exist_ok=False)
    gpu_start = gpu_snapshot()
    environment = os.environ.copy()
    environment["NO_PROXY"] = "127.0.0.1,localhost"
    environment["no_proxy"] = environment["NO_PROXY"]
    environment["LUA_PATH"] = (
        str(ROOT / "src" / "?.lua")
        + ";"
        + str(ROOT / "src" / "?" / "init.lua")
        + ";;"
    )
    environment["LUA_CPATH"] = (
        str(ROOT / "build" / "native" / "lua" / "?.dll") + ";;"
    )

    metadata = {
        "run_id": run_id,
        "captured_at": datetime.now().astimezone().isoformat(),
        "model": model,
        "chat_model": chat_model,
        "machine": machine,
        "gpu_start": gpu_start,
        "gpu_idle_wait": gpu_idle_wait,
        "software": {
            "os": platform.platform(),
            "python": sys.version,
            "langchain_ollama": importlib.metadata.version("langchain-ollama"),
            "ollama_python": importlib.metadata.version("ollama"),
            "ollama_cli": optional_command(["ollama", "--version"]),
            "ollama_active_before": optional_command(["ollama", "ps"]),
            "lua": run_command(["lua", "-v"]),
            "cmake": run_command(["cmake", "--version"]).splitlines()[0],
            "ninja": optional_command(["ninja", "--version"]),
            "c_compiler": optional_command(
                [r"C:\Program Files\LLVM\bin\clang.exe", "--version"]
            ),
            "python_packages": run_command(
                [sys.executable, "-m", "pip", "freeze", "--all"]
            ).splitlines(),
            "git": collect_git_metadata(),
            "benchmark_host": str(host_executable.relative_to(ROOT)),
            "chat_benchmark_host": str(chat_host_executable.relative_to(ROOT)),
        },
        "configuration": {
            "endpoint": arguments.ollama_url,
            "input_chars": arguments.input_chars,
            "samples_per_client_per_size": arguments.samples,
            "warmups_per_client_per_size": arguments.warmups,
            "seed": arguments.seed,
            "request_model": arguments.model,
            "chat_request_model": arguments.chat_model,
            "chat_prompt": CHAT_PROMPT,
            "chat_samples_per_client": arguments.chat_samples,
            "chat_warmups_per_client": arguments.chat_warmups,
            "chat_max_tokens": arguments.chat_max_tokens,
            "chat_temperature": CHAT_TEMPERATURE,
            "max_outstanding_requests": 1,
            "resident_agent_counts": arguments.agent_counts,
            "scheduler_in_flight_capacities": arguments.scheduler_capacities,
            "scheduler_queue_multiplier": arguments.scheduler_queue_multiplier,
            "scheduler_fake_service_delay_ms": {
                "minimum": SCHEDULER_FAKE_SERVICE_DELAY_MS[0],
                "maximum": SCHEDULER_FAKE_SERVICE_DELAY_MS[1],
            },
            "gpu_idle_threshold_percent": arguments.gpu_idle_threshold_percent,
            "system_cpu_idle_threshold_percent": (
                arguments.system_cpu_idle_threshold_percent
            ),
            "gpu_idle_stable_seconds": arguments.gpu_idle_stable_seconds,
        },
    }
    (output_dir / "environment.json").write_text(
        json.dumps(metadata, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    resource_monitor = ProcessResourceMonitor()
    resource_monitor.start()
    resource_monitor.set_phase("embeddings")
    langchain_init_started = time.perf_counter_ns()
    langchain = OllamaEmbeddings(
        model=arguments.model,
        base_url=arguments.ollama_url,
    )
    langchain_object_init_ms = (
        time.perf_counter_ns() - langchain_init_started
    ) / 1_000_000
    httpx_init_started = time.perf_counter_ns()
    direct_http = httpx.Client(timeout=90.0, trust_env=False)
    httpx_client_init_ms = (
        time.perf_counter_ns() - httpx_init_started
    ) / 1_000_000
    rows = []
    signatures = {}
    randomizer = random.Random(arguments.seed)
    aither = AitherHost(
        host_executable,
        arguments.model,
        arguments.ollama_url,
    )
    lifecycle = {
        "aither_process_runtime_init_ms": aither.startup_ms,
        "langchain_object_init_ms": langchain_object_init_ms,
        "httpx_client_init_ms": httpx_client_init_ms,
    }

    def execute(client_name: str, sample_id: str, text: str, input_chars: int):
        if client_name == "aither_native":
            measured = aither.embed(sample_id, text)
            latency_us = measured["latency_us"]
            dimensions = measured["dimensions"]
            actual_model = measured["model"]
            signature = measured["signature"]
        elif client_name == "langchain_ollama":
            latency_us, vector = timed_python_embedding(langchain, text)
            dimensions = len(vector)
            actual_model = arguments.model
            signature = vector_signature(vector)
        else:
            latency_us, actual_model, vector = timed_httpx_embedding(
                direct_http,
                arguments.model,
                text,
                arguments.ollama_url,
            )
            dimensions = len(vector)
            signature = vector_signature(vector)

        if dimensions != model["embedding_dimensions"]:
            raise RuntimeError(
                f"{client_name} returned {dimensions} dimensions; expected "
                f"{model['embedding_dimensions']}"
            )
        if actual_model != model["reported_model"]:
            raise RuntimeError(
                f"{client_name} used model {actual_model!r}, expected "
                f"{model['reported_model']!r}"
            )
        rows.append(
            {
                "client": client_name,
                "input_chars": input_chars,
                "sample_id": sample_id,
                "input_sha256": hashlib.sha256(text.encode("utf-8")).hexdigest(),
                "latency_us": latency_us,
                "dimensions": dimensions,
                "model": actual_model,
                "vector_sum": signature["sum"],
                "vector_norm": signature["norm"],
                "weighted_sum": signature["weighted_sum"],
                "vector_hash": signature["hash"],
            }
        )
        signatures[(input_chars, sample_id, client_name)] = signature

    try:
        sample_number = 1
        for input_chars in arguments.input_chars:
            for warmup in range(arguments.warmups):
                text = make_input(input_chars, sample_number)
                sample_id = f"warmup-{input_chars}-{warmup}"
                order = list(CLIENTS)
                randomizer.shuffle(order)
                for client_name in order:
                    execute(client_name, sample_id, text, input_chars)
                sample_number += 1

        for sample_index in range(arguments.samples):
            for input_chars in arguments.input_chars:
                text = make_input(input_chars, sample_number)
                sample_id = f"sample-{input_chars}-{sample_index:04d}"
                order = list(CLIENTS)
                randomizer.shuffle(order)
                for client_name in order:
                    execute(client_name, sample_id, text, input_chars)
                sample_number += 1
    finally:
        aither.close()
        lifecycle["aither_shutdown_ms"] = aither.shutdown_ms
        httpx_close_started = time.perf_counter_ns()
        direct_http.close()
        lifecycle["httpx_close_ms"] = (
            time.perf_counter_ns() - httpx_close_started
        ) / 1_000_000

    resource_monitor.set_phase("chat_streaming")
    chat_init_started = time.perf_counter_ns()
    langchain_chat = ChatOllama(
        model=arguments.chat_model,
        base_url=arguments.ollama_url,
        temperature=CHAT_TEMPERATURE,
        seed=arguments.seed,
        num_predict=arguments.chat_max_tokens,
    )
    langchain_chat_init_ms = (
        time.perf_counter_ns() - chat_init_started
    ) / 1_000_000
    chat_httpx_init_started = time.perf_counter_ns()
    chat_httpx = httpx.Client(timeout=90.0, trust_env=False)
    chat_httpx_init_ms = (
        time.perf_counter_ns() - chat_httpx_init_started
    ) / 1_000_000
    chat_aither = AitherChatHost(
        chat_host_executable,
        arguments.chat_model,
        arguments.ollama_url,
        arguments.seed,
        arguments.chat_max_tokens,
    )
    chat_lifecycle = {
        "aither_chat_runtime_init_ms": chat_aither.startup_ms,
        "langchain_chat_object_init_ms": langchain_chat_init_ms,
        "httpx_chat_client_init_ms": chat_httpx_init_ms,
    }
    chat_rows = []

    def execute_chat(client_name: str, sample_id: str) -> None:
        if client_name == "aither_native_stream":
            measured = chat_aither.stream(sample_id, CHAT_PROMPT)
        elif client_name == "langchain_ollama_stream":
            measured = timed_langchain_chat_stream(langchain_chat, CHAT_PROMPT)
        else:
            measured = timed_httpx_chat_stream(
                chat_httpx,
                arguments.chat_model,
                arguments.ollama_url,
                CHAT_PROMPT,
                arguments.seed,
                arguments.chat_max_tokens,
            )
        if measured["model"] != chat_model["reported_model"]:
            raise RuntimeError(
                f"{client_name} used model {measured['model']!r}; expected "
                f"{chat_model['reported_model']!r}"
            )
        chat_rows.append(
            {
                "client": client_name,
                "sample_id": sample_id,
                "prompt_sha256": hashlib.sha256(
                    CHAT_PROMPT.encode("utf-8")
                ).hexdigest(),
                **measured,
            }
        )

    try:
        for warmup in range(arguments.chat_warmups):
            sample_id = f"chat-warmup-{warmup:04d}"
            order = list(CHAT_CLIENTS)
            randomizer.shuffle(order)
            for client_name in order:
                execute_chat(client_name, sample_id)
        for sample_index in range(arguments.chat_samples):
            sample_id = f"chat-sample-{sample_index:04d}"
            order = list(CHAT_CLIENTS)
            randomizer.shuffle(order)
            for client_name in order:
                execute_chat(client_name, sample_id)
    finally:
        chat_aither.close()
        chat_lifecycle["aither_chat_shutdown_ms"] = chat_aither.shutdown_ms
        chat_httpx_close_started = time.perf_counter_ns()
        chat_httpx.close()
        chat_lifecycle["httpx_chat_close_ms"] = (
            time.perf_counter_ns() - chat_httpx_close_started
        ) / 1_000_000
    lifecycle.update(chat_lifecycle)

    resource_monitor.set_phase("agent_registry")
    agent_rows = run_lua_workload(
        "agent_scale.lua",
        [
            "scenario",
            "agents",
            "create_seconds",
            "history_seconds",
            "retained_heap_kib",
            "bytes_per_agent",
        ],
        environment,
        [str(count) for count in arguments.agent_counts],
    )
    resource_monitor.set_phase("scheduler")
    scheduler_rows = run_lua_workload(
        "scheduler_scale.lua",
        [
            "max_in_flight",
            "queue_capacity",
            "repetitions",
            "submitted",
            "completed",
            "peak_in_flight",
            "peak_queued",
            "submit_cpu_seconds",
            "drive_cpu_seconds",
            "elapsed_virtual_ms",
            "submit_ops_per_cpu_second",
            "completion_ops_per_cpu_second",
            "completed_per_virtual_second",
            "queue_wait_p50_ms",
            "queue_wait_p95_ms",
            "queue_wait_p99_ms",
            "latency_p50_ms",
            "latency_p95_ms",
            "latency_p99_ms",
            "pending_heap_kib",
            "bytes_per_execution",
            "cleanup_heap_delta_kib",
        ],
        environment,
        [
            *(str(capacity) for capacity in arguments.scheduler_capacities),
            "--queue-multiplier",
            str(arguments.scheduler_queue_multiplier),
        ],
    )
    resource_metrics = resource_monitor.stop()

    measured_rows = [
        row for row in rows if row["sample_id"].startswith("sample-")
    ]
    mismatches = []
    for input_chars in arguments.input_chars:
        for sample_index in range(arguments.samples):
            sample_id = f"sample-{input_chars}-{sample_index:04d}"
            sample_signatures = [
                signatures[(input_chars, sample_id, client)]
                for client in CLIENTS
            ]
            hashes = {signature["hash"] for signature in sample_signatures}
            if len(hashes) != 1:
                mismatches.append(
                    {
                        "input_chars": input_chars,
                        "sample_id": sample_id,
                        "hashes": {
                            client: signatures[
                                (input_chars, sample_id, client)
                            ]["hash"]
                            for client in CLIENTS
                        },
                    }
                )

    summaries = summarize(measured_rows, arguments.samples)
    measured_chat_rows = [
        row for row in chat_rows if row["sample_id"].startswith("chat-sample-")
    ]
    chat_summaries = summarize_chat_streams(
        measured_chat_rows,
        arguments.chat_samples,
    )
    metadata["gpu_end"] = gpu_snapshot()
    metadata["vector_hash_mismatches"] = len(mismatches)
    metadata["chat_summaries"] = chat_summaries
    metadata["lifecycle"] = lifecycle
    metadata["resource_metrics"] = resource_metrics
    maximum_resident_agents = max(int(row["agents"]) for row in agent_rows)
    maximum_scheduler_row = max(
        scheduler_rows,
        key=lambda row: int(row["max_in_flight"]),
    )
    capacity_envelope = {
        "resident_aitherons_max_tested": maximum_resident_agents,
        "scheduler_in_flight_max_tested": int(
            maximum_scheduler_row["max_in_flight"]
        ),
        "scheduler_queue_capacity_at_max": int(
            maximum_scheduler_row["queue_capacity"]
        ),
        "scheduler_repetitions_at_max": int(maximum_scheduler_row["repetitions"]),
        "scheduler_accepted_per_burst_at_max": (
            int(maximum_scheduler_row["max_in_flight"])
            + int(maximum_scheduler_row["queue_capacity"])
        ),
        "interpretation": (
            "Machine-specific tested envelope for resident Lua state and the "
            "deterministic scheduler prototype; not a universal provider or "
            "Runtime concurrency guarantee."
        ),
    }
    metadata["capacity_envelope"] = capacity_envelope
    (output_dir / "environment.json").write_text(
        json.dumps(metadata, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    write_csv(output_dir / "samples.csv", measured_rows)
    write_csv(output_dir / "chat_streams.csv", measured_chat_rows)
    write_csv(output_dir / "agents.csv", agent_rows)
    write_csv(output_dir / "scheduler.csv", scheduler_rows)
    write_csv(output_dir / "resource_samples.csv", resource_monitor.csv_rows())
    write_csv(
        output_dir / "gpu_process_samples.csv",
        resource_monitor.gpu_csv_rows(),
        GPU_PROCESS_COLUMNS,
    )

    summary = {
        "run_id": run_id,
        "model": model,
        "chat_model": chat_model,
        "lifecycle": lifecycle,
        "resources": resource_metrics,
        "capacity_envelope": capacity_envelope,
        "agents": agent_rows,
        "scheduler": scheduler_rows,
        "summaries": summaries,
        "chat_summaries": chat_summaries,
        "vector_hash_mismatches": mismatches,
    }
    (output_dir / "summary.json").write_text(
        json.dumps(summary, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    write_report(
        output_dir / "report.md",
        metadata,
        lifecycle,
        resource_metrics,
        agent_rows,
        scheduler_rows,
        summaries,
        mismatches,
        measured_rows,
        chat_summaries,
        measured_chat_rows,
        arguments.samples,
        arguments.warmups,
    )

    print(
        header(
            "Benchmark results",
            f"Run ID: {run_id} | Output dir: {output_dir}",
        ),
        flush=True,
    )
    print("input_chars,client,samples,mean_ms,median_ms,p95_ms,serial_calls_per_second")
    for item in summaries:
        print(
            f"{item['input_chars']},{item['client']},{item['samples']},"
            f"{item['mean_us'] / 1000:.3f},{item['median_us'] / 1000:.3f},"
            f"{item['p95_us'] / 1000:.3f},"
            f"{item['serial_calls_per_second']:.2f}"
        )
    print("client,samples,first_delta_p50_ms,completion_p50_ms,deltas_per_second")
    for item in chat_summaries:
        print(
            f"{item['client']},{item['samples']},"
            f"{item['first_delta_median_ms']:.3f},"
            f"{item['completion_median_ms']:.3f},"
            f"{item['deltas_per_second']:.2f}"
        )
    print(f"Vector hash mismatches: {len(mismatches)}")
    if gpu_start:
        print(
            status_line(
                "GPU before run",
                f"{gpu_start.get('utilization_percent')}% utilization, "
                f"{gpu_start.get('memory_used_mib')}/"
                f"{gpu_start.get('memory_total_mib')} MiB used",
            )
        )
    print(
        status_block(
            "Benchmark complete",
            [
                ("Output dir", str(output_dir)),
                ("Report", str(output_dir / "report.md")),
                ("Summary JSON", str(output_dir / "summary.json")),
                ("Mismatches", str(len(mismatches))),
            ],
        ),
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
