#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""LangChain + Ollama comparative benchmark.

This benchmark mirrors the resident Aitheron capacity benchmark structure
(matrix of scales, workload profiles, per-phase timing, memory sampling,
CSV/JSON/Markdown reports) but uses LangChain's ChatOllama against a local
Ollama endpoint instead of the Aither Runtime.

It is intentionally a *comparative* workload: LangChain is stateless per
request, so "resident" sessions are simulated client-side by keeping the
conversation history in memory and re-sending it on every turn. This measures
the end-to-end cost of sustaining N independent conversation sessions through
LangChain + Ollama, which is the closest available Python-equivalent workload
for comparison against Aither's resident Aitherons.

Usage:
    python benchmarks/langchain/benchmark.py <scale> <profile>

Arguments:
    scale   Target number of concurrent resident sessions (positive integer).
    profile Workload profile:
        empty             Create sessions only; no chat turns.
        history_one_turn  One completed chat turn per session.
        functional        One chat turn + a second operation per session.
        operations        Three chat turns per session.

Options:
    --ollama-url URL      Ollama base URL (default: http://127.0.0.1:11434).
    --model MODEL         Ollama model name (default: llama3.2:latest).
    --batch-size N        Session creation/chat batch size (default: 100).
    --output csv|json     Output format (default: csv).
    --no-ollama           Run in synthetic mode without calling Ollama
                          (measures client-side overhead only).
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import statistics
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import Optional

try:
    from langchain_ollama import ChatOllama
except Exception:  # pragma: no cover - LangChain may not be installed
    ChatOllama = None  # type: ignore[assignment]

try:
    import psutil
except Exception:  # pragma: no cover - psutil may not be installed
    psutil = None  # type: ignore[assignment]

ROOT = Path(__file__).resolve().parents[1]

DEFAULT_PROFILES = ("empty", "history_one_turn", "functional", "operations")
DEFAULT_BATCH_SIZE = 100
PROCESS_TIMEOUT_SECONDS = 300


def now_iso() -> str:
    return datetime.now().astimezone().isoformat()


def percentile(sorted_values: list[float], percentage: float) -> float:
    if not sorted_values:
        return 0.0
    ordered = sorted(sorted_values)
    n = len(ordered)
    idx = max(1, math.ceil(n * percentage / 100.0))
    return ordered[idx - 1]


import math  # noqa: E402  (kept after use for clarity)


class ProcessSnapshot:
    def __init__(self) -> None:
        self.process = psutil.Process(os.getpid()) if psutil else None

    def sample(self) -> dict:
        if self.process is None:
            return {"rss_bytes": 0, "private_bytes": 0}
        try:
            info = self.process.memory_info()
            full = self.process.memory_full_info()
            return {
                "rss_bytes": int(info.rss),
                "private_bytes": int(getattr(full, "uss", 0) or 0),
            }
        except Exception:
            return {"rss_bytes": 0, "private_bytes": 0}


class SyntheticOllama:
    """Deterministic synthetic replacement for Ollama when it is unavailable.

    Returns a response containing the last user message content, prefixed with
    a monotonically increasing turn counter. No real model inference is used.
    """

    def __init__(self, model: str = "synthetic-benchmark-model") -> None:
        self.model = model
        self.turn_counter = 0

    def chat(self, messages: list[dict], **kwargs) -> dict:
        self.turn_counter += 1
        last_user = ""
        for message in reversed(messages):
            if message.get("role") == "user":
                last_user = message.get("content", "")
                break
        return {
            "message": {
                "role": "assistant",
                "content": f"synthetic-turn-{self.turn_counter}:{last_user}",
            },
            "model": self.model,
        }


def build_sessions(scale: int, profile: str) -> list[dict]:
    sessions = []
    needs_instructions = profile in ("functional", "operations")
    needs_history = profile in ("history_one_turn", "functional", "operations")
    for index in range(1, scale + 1):
        session = {
            "id": index,
            "name": f"session-{index}",
            "instructions": (
                f"Benchmark instructions for session {index}. "
                "Unique instruction payload. " * 8
            )
            if needs_instructions
            else "",
            "history": [],
        }
        sessions.append(session)
    return sessions, needs_history


def run_chat_turn(
    model, session: dict, user_content: str
) -> tuple[bool, Optional[dict], float]:
    started = time.perf_counter()
    try:
        messages = []
        if session["instructions"]:
            messages.append({"role": "system", "content": session["instructions"]})
        messages.extend(session["history"])
        messages.append({"role": "user", "content": user_content})

        response = model.chat(messages)
        elapsed = time.perf_counter() - started

        assistant_content = (
            response.get("message", {}).get("content", "")
            if isinstance(response, dict)
            else str(response)
        )
        session["history"].append(
            {"role": "user", "content": user_content}
        )
        session["history"].append(
            {"role": "assistant", "content": assistant_content}
        )
        return True, response, elapsed
    except Exception as error:  # pragma: no cover - defensive
        elapsed = time.perf_counter() - started
        return False, {"error": str(error)}, elapsed


def run_benchmark(scale: int, profile: str, batch_size: int, model) -> list[dict]:
    sessions, needs_history = build_sessions(scale, profile)
    rows: list[dict] = {}

    def record(phase: str, metrics: dict) -> None:
        row = {
            "phase": phase,
            "scale": scale,
            "profile": profile,
            "path": "langchain",
            **metrics,
        }
        rows[phase] = row

    # Phase: create
    snap = ProcessSnapshot()
    before = snap.sample()
    create_started = time.perf_counter()
    successes = 0
    failures = 0
    for batch_start in range(0, scale, batch_size):
        batch_end = min(batch_start + batch_size, scale)
        for _ in range(batch_start, batch_end):
            successes += 1  # session objects are created in build_sessions
    create_elapsed = time.perf_counter() - create_started
    after = snap.sample()
    record("create", {
        "count": successes,
        "elapsed_seconds": create_elapsed,
        "ops_per_second": (successes / create_elapsed) if create_elapsed > 0 else 0.0,
        "success_count": successes,
        "failed_count": failures,
        "rejected_count": 0,
        "completed_count": 0,
        "heap_delta_bytes": after["rss_bytes"] - before["rss_bytes"],
        "p50_ms": 0.0, "p95_ms": 0.0, "p99_ms": 0.0,
        "peak_rss_bytes": after["rss_bytes"],
        "peak_private_bytes": after["private_bytes"],
    })

    # Phase: operation
    snap = ProcessSnapshot()
    before = snap.sample()
    op_started = time.perf_counter()
    op_successes = 0
    op_failures = 0
    op_completed = 0
    latencies: list[float] = []

    operation_count = 0
    if profile == "history_one_turn":
        operation_count = 1
    elif profile == "functional":
        operation_count = 2
    elif profile == "operations":
        operation_count = 3

    for batch_start in range(0, scale, batch_size):
        batch_end = min(batch_start + batch_size, scale)
        for offset in range(batch_start, batch_end):
            session = sessions[offset]
            for op in range(1, operation_count + 1):
                ok, response, elapsed = run_chat_turn(
                    model, session, f"question-{session['id']}-op-{op}"
                )
                latencies.append(elapsed)
                if ok:
                    op_successes += 1
                    op_completed += 1
                else:
                    op_failures += 1

    op_elapsed = time.perf_counter() - op_started
    latencies.sort()
    after = snap.sample()
    record("operation", {
        "count": scale,
        "elapsed_seconds": op_elapsed,
        "ops_per_second": (op_completed / op_elapsed) if op_elapsed > 0 else 0.0,
        "success_count": op_successes,
        "failed_count": op_failures,
        "rejected_count": 0,
        "completed_count": op_completed,
        "heap_delta_bytes": after["rss_bytes"] - before["rss_bytes"],
        "p50_ms": percentile(latencies, 50) * 1000.0,
        "p95_ms": percentile(latencies, 95) * 1000.0,
        "p99_ms": percentile(latencies, 99) * 1000.0,
        "peak_rss_bytes": after["rss_bytes"],
        "peak_private_bytes": after["private_bytes"],
    })

    # Phase: cleanup (drop histories)
    snap = ProcessSnapshot()
    before = snap.sample()
    cleanup_started = time.perf_counter()
    for session in sessions:
        session["history"] = []
    cleanup_elapsed = time.perf_counter() - cleanup_started
    after = snap.sample()
    record("cleanup", {
        "count": 0,
        "elapsed_seconds": cleanup_elapsed,
        "ops_per_second": 0.0,
        "success_count": 0,
        "failed_count": 0,
        "rejected_count": 0,
        "completed_count": 0,
        "heap_delta_bytes": after["rss_bytes"] - before["rss_bytes"],
        "p50_ms": 0.0, "p95_ms": 0.0, "p99_ms": 0.0,
        "peak_rss_bytes": after["rss_bytes"],
        "peak_private_bytes": after["private_bytes"],
    })

    return list(rows.values())


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="LangChain + Ollama comparative resident-session benchmark."
    )
    parser.add_argument("scale", type=int, help="number of concurrent sessions")
    parser.add_argument(
        "profile",
        choices=DEFAULT_PROFILES,
        help="workload profile",
    )
    parser.add_argument(
        "--ollama-url",
        default="http://127.0.0.1:11434",
        help="Ollama base URL",
    )
    parser.add_argument(
        "--model",
        default="llama3.2:latest",
        help="Ollama model name",
    )
    parser.add_argument(
        "--batch-size",
        type=int,
        default=DEFAULT_BATCH_SIZE,
        help="batch size",
    )
    parser.add_argument(
        "--output",
        choices=("csv", "json"),
        default="csv",
        help="output format",
    )
    parser.add_argument(
        "--no-ollama",
        action="store_true",
        help="run in synthetic mode without calling Ollama",
    )
    return parser.parse_args()


def main() -> int:
    arguments = parse_arguments()

    if arguments.scale <= 0:
        print("scale must be a positive integer", file=sys.stderr)
        return 2

    model = None
    if not arguments.no_ollama:
        if ChatOllama is None:
            print(
                "langchain-ollama is not installed; falling back to synthetic mode",
                file=sys.stderr,
            )
            arguments.no_ollama = True
        else:
            try:
                model = ChatOllama(
                    model=arguments.model,
                    base_url=arguments.ollama_url,
                )
            except Exception as error:  # pragma: no cover - network/model errors
                print(
                    f"could not connect to Ollama ({error}); falling back to synthetic mode",
                    file=sys.stderr,
                )
                arguments.no_ollama = True
                model = None

    if arguments.no_ollama:
        model = SyntheticOllama(model=arguments.model)

    rows = run_benchmark(
        scale=arguments.scale,
        profile=arguments.profile,
        batch_size=arguments.batch_size,
        model=model,
    )

    if arguments.output == "json":
        print(json.dumps(rows, indent=2))
    else:
        fields = [
            "phase", "scale", "profile", "path", "count", "elapsed_seconds",
            "ops_per_second", "success_count", "failed_count", "rejected_count",
            "completed_count", "heap_delta_bytes", "p50_ms", "p95_ms", "p99_ms",
            "peak_rss_bytes", "peak_private_bytes",
        ]
        print(",".join(fields))
        for row in rows:
            values = [str(row.get(field, "")) for field in fields]
            print(",".join(values))

    return 0


if __name__ == "__main__":
    sys.exit(main())
