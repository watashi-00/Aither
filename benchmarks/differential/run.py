#!/usr/bin/env python3
"""Differential benchmark: Aither (Java) vs Spring AI vs LangChain.

One command from the repository root:

    python3 benchmarks/differential/run.py

Builds the Aither Java SDK from this checkout, resolves the Spring AI and
LangChain4j dependencies with Maven, creates a venv with LangChain
(Python), starts a loopback OpenAI-compatible fake provider with a fixed
delay, and runs each contender in its own process against the same
workload: N resident conversations, each with unique 256-character
instructions and one seeded turn, then sequential and concurrent turns.

Results land in benchmarks/differential/results/<run-id>/ as
results.json and report.md. See README.md for methodology and limits.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
REPLY = "Benchmark reply: the resident conversation is working as expected."
SEED_DELAY_S = 0.005
TURN_DELAY_S = 0.050
FAKE_PROVIDER_BACKLOG = 512


REQUEST_COUNT = [0]


class FakeProvider(BaseHTTPRequestHandler):
    """OpenAI-compatible chat completions with a fixed, declared delay.

    Seed turns (message contains [seed]) wait 5 ms so creating 10,000
    residents is not dominated by provider delay; measured turns
    ([turn]) wait 50 ms, the same for every contender.
    """

    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        # Avoid Nagle/delayed-ACK interaction adding ~40 ms to some
        # HTTP clients; the declared provider delay must be the delay.
        import socket

        self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    def log_message(self, *args):  # noqa: D102 - silence access log
        pass

    def do_POST(self):  # noqa: N802 - BaseHTTPRequestHandler API
        REQUEST_COUNT[0] += 1
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length) if length else b""
        delay = TURN_DELAY_S
        try:
            messages = json.loads(body or b"{}").get("messages") or []
            last = str(messages[-1].get("content", "")) if messages else ""
            if last.startswith("[seed]"):
                delay = SEED_DELAY_S
        except (json.JSONDecodeError, AttributeError):
            pass
        time.sleep(delay)
        try:
            streaming = bool(json.loads(body or b"{}").get("stream"))
        except json.JSONDecodeError:
            streaming = False
        if streaming:
            chunk = json.dumps(
                {
                    "id": "chatcmpl-benchmark",
                    "object": "chat.completion.chunk",
                    "created": 0,
                    "model": "fake-model",
                    "choices": [
                        {
                            "index": 0,
                            "delta": {"role": "assistant", "content": REPLY},
                            "finish_reason": None,
                        }
                    ],
                }
            )
            final = json.dumps(
                {
                    "id": "chatcmpl-benchmark",
                    "object": "chat.completion.chunk",
                    "created": 0,
                    "model": "fake-model",
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {
                        "prompt_tokens": 32,
                        "completion_tokens": 12,
                        "total_tokens": 44,
                    },
                }
            )
            payload = f"data: {chunk}\n\ndata: {final}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        payload = json.dumps(
            {
                "id": "chatcmpl-benchmark",
                "object": "chat.completion",
                "created": 0,
                "model": "fake-model",
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": REPLY},
                        "finish_reason": "stop",
                    }
                ],
                "usage": {"prompt_tokens": 32, "completion_tokens": 12, "total_tokens": 44},
            }
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


class FakeProviderServer(ThreadingHTTPServer):
    request_queue_size = FAKE_PROVIDER_BACKLOG


def rss_kib(pid: int) -> int:
    try:
        for line in Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except FileNotFoundError:
        return 0
    return 0


def percentile(values: list[float], pct: float) -> float:
    ordered = sorted(values)
    index = max(1, math.ceil(len(ordered) * pct / 100.0))
    return ordered[index - 1]


def run_contender(name: str, command: list[str], env: dict) -> dict:
    print(f"== {name}: {' '.join(command)}", flush=True)
    proc = subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
    )
    result: dict = {"contender": name}
    peak = [0]
    stop = threading.Event()

    def sample_peak() -> None:
        while not stop.is_set():
            peak[0] = max(peak[0], rss_kib(proc.pid))
            time.sleep(0.02)

    sampler = threading.Thread(target=sample_peak, daemon=True)
    sampler.start()
    try:
        for line in proc.stdout:
            line = line.strip()
            if line.startswith("HEAP "):
                result["heap_bytes"] = int(line.split()[1])
            elif line == "READY_INIT":
                result["rss_init_kib"] = rss_kib(proc.pid)
                result["heap_init_bytes"] = result.pop("heap_bytes", 0)
                proc.stdin.write("\n")
                proc.stdin.flush()
            elif line == "READY_RESIDENTS":
                result["rss_residents_kib"] = rss_kib(proc.pid)
                result["heap_residents_bytes"] = result.pop("heap_bytes", 0)
                proc.stdin.write("\n")
                proc.stdin.flush()
            elif line.startswith("RESULT "):
                result.update(json.loads(line[len("RESULT "):]))
            elif line:
                print(f"[{name}] {line}", flush=True)
        proc.wait(timeout=60)
    finally:
        stop.set()
        sampler.join(timeout=2)
    if proc.returncode != 0:
        raise RuntimeError(f"{name} exited with {proc.returncode}")
    result["rss_peak_kib"] = peak[0]
    return result


def build_aither_jar(work: Path, env: dict) -> Path:
    """Compile the Java SDK from this checkout into a jar with natives."""
    native_build = ROOT / "build" / "native"
    if not (native_build / "libaither_java.so").exists():
        lua_root = ROOT / "native" / ".deps" / "lua-5.5.1"
        if not (lua_root / "include" / "lua.h").exists():
            subprocess.run(
                ["bash", "native/scripts/setup_lua_linux.sh"], cwd=ROOT, env=env, check=True
            )
        subprocess.run(
            [
                "cmake", "-S", "native", "-B", "build/native",
                "-DCMAKE_BUILD_TYPE=Release",
                "-DAITHER_BUILD_JAVA_SDK=ON",
                f"-DLUA_INCLUDE_DIR={lua_root / 'include'}",
                f"-DLUA_LIBRARY={lua_root / 'liblua5.5.so.0'}",
                f"-DAITHER_LUA_RUNTIME_LIBRARY={lua_root / 'liblua5.5.so.0'}",
            ],
            cwd=ROOT, env=env, check=True,
        )
        subprocess.run(
            ["cmake", "--build", "build/native", "--parallel"],
            cwd=ROOT, env=env, check=True,
        )
    classes = work / "aither-classes"
    if classes.exists():
        shutil.rmtree(classes)
    classes.mkdir(parents=True)
    sources = [
        str(p)
        for p in (ROOT / "sdks/aither-java/runtime/src/main/java").rglob("*.java")
    ]
    # Resolve the SDK's own compile/runtime dependencies from its POM
    # (JSpecify today) instead of compiling with an empty classpath, so
    # a future SDK dependency does not break this harness again. The
    # resolved classpath is also added to the contender runtime below.
    sdk_cp_file = work / "aither-classpath.txt"
    subprocess.run(
        [
            "mvn", "-q", "-f", str(ROOT / "sdks/aither-java/runtime/pom.xml"),
            "org.apache.maven.plugins:maven-dependency-plugin:3.8.1:build-classpath",
            f"-Dmdep.outputFile={sdk_cp_file}",
            "-DincludeScope=runtime",
        ],
        env=env, check=True,
    )
    sdk_classpath = sdk_cp_file.read_text().strip()
    javac = ["javac", "--release", "17", "-d", str(classes)]
    if sdk_classpath:
        javac += ["-cp", sdk_classpath]
    subprocess.run([*javac, *sources], env=env, check=True)
    runtime_res = classes / "META-INF/aither/runtime"
    shutil.copytree(ROOT / "src/aither", runtime_res / "aither")
    native_res = classes / "META-INF/aither/native/linux-x86_64"
    native_res.mkdir(parents=True)
    for name in ("libaither_java.so", "libaither_shim.so"):
        shutil.copy(native_build / name, native_res / name)
    lua_lib = ROOT / "native/.deps/lua-5.5.1/liblua5.5.so.0"
    if lua_lib.exists():
        shutil.copy(lua_lib, native_res / "liblua5.5.so.0")
    for module in ("transport", "fs"):
        dest = native_res / "lua/aither" / module
        dest.mkdir(parents=True)
        shutil.copy(
            native_build / "lua/aither" / module / "_native.so", dest / "_native.so"
        )
    jar = work / "aither-sdk-benchmark.jar"
    subprocess.run(
        ["jar", "--create", "--file", str(jar), "-C", str(classes), "."],
        env=env, check=True,
    )
    return jar


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--residents", type=int, default=10000)
    parser.add_argument("--sequential-turns", type=int, default=200)
    parser.add_argument("--concurrent-turns", type=int, default=640)
    parser.add_argument("--concurrency", type=int, default=64)
    parser.add_argument(
        "--contenders",
        default="aither,spring-ai,langchain4j,langchain-python",
        help="comma-separated subset to run",
    )
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    contenders = [c.strip() for c in args.contenders.split(",") if c.strip()]

    env = dict(os.environ)
    # Contenders only talk to the loopback fake provider; a proxy from the
    # host environment must not intercept or distort those calls.
    for key in list(env):
        if key.lower().endswith("_proxy"):
            del env[key]
    work = HERE / ".work"
    work.mkdir(exist_ok=True)

    server = FakeProviderServer(("127.0.0.1", 0), FakeProvider)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{server.server_address[1]}"
    print(f"fake provider at {base_url}", flush=True)

    java_contenders = [c for c in contenders if c != "langchain-python"]
    classpath = ""
    if java_contenders:
        if not args.skip_build:
            aither_jar = build_aither_jar(work, env)
            (work / "aither-jar.txt").write_text(str(aither_jar))
            subprocess.run(
                [
                    "mvn", "-q", "-f", str(HERE / "java/pom.xml"),
                    "package", "-DskipTests",
                    f"-Daither.jar={aither_jar}",
                ],
                env=env, check=True,
            )
            subprocess.run(
                [
                    "mvn", "-q", "-f", str(HERE / "java/pom.xml"),
                    "org.apache.maven.plugins:maven-dependency-plugin:3.8.1:build-classpath",
                    f"-Dmdep.outputFile={work / 'cp.txt'}",
                    f"-Daither.jar={aither_jar}",
                ],
                env=env, check=True,
            )
        aither_jar = Path((work / "aither-jar.txt").read_text().strip())
        sdk_cp_file = work / "aither-classpath.txt"
        classpath = os.pathsep.join(
            part
            for part in [
                str(HERE / "java/target/classes"),
                str(aither_jar),
                sdk_cp_file.read_text().strip() if sdk_cp_file.exists() else "",
                (work / "cp.txt").read_text().strip(),
            ]
            if part
        )

    python_bin = sys.executable
    if "langchain-python" in contenders and not args.skip_build:
        venv = work / "venv"
        if not (venv / "bin/python").exists():
            subprocess.run([sys.executable, "-m", "venv", str(venv)], check=True)
            subprocess.run(
                [
                    str(venv / "bin/pip"), "install", "-q",
                    "-r", str(HERE / "requirements.txt"),
                ],
                check=True,
            )
        python_bin = str(venv / "bin/python")
    elif "langchain-python" in contenders:
        python_bin = str(work / "venv/bin/python")

    results = []
    for name in contenders:
        if name == "langchain-python":
            command = [
                python_bin, str(HERE / "langchain_python.py"),
                "--base-url", base_url,
                "--residents", str(args.residents),
                "--sequential-turns", str(args.sequential_turns),
                "--concurrent-turns", str(args.concurrent_turns),
                "--concurrency", str(args.concurrency),
            ]
        else:
            command = [
                "java", "-Xms64m", "-Xmx512m", "-cp", classpath,
                "bench.Main", name, base_url,
                str(args.residents), str(args.sequential_turns),
                str(args.concurrent_turns), str(args.concurrency),
            ]
        REQUEST_COUNT[0] = 0
        result = run_contender(name, command, env)
        result["provider_requests"] = REQUEST_COUNT[0]
        results.append(result)

    for result in results:
        seq = result.pop("sequential_turn_ms")
        conc = result.pop("concurrent_turn_ms")
        result["sequential_p50_ms"] = percentile(seq, 50)
        result["sequential_p95_ms"] = percentile(seq, 95)
        result["sequential_p99_ms"] = percentile(seq, 99)
        result["concurrent_p50_ms"] = percentile(conc, 50)
        result["concurrent_p95_ms"] = percentile(conc, 95)
        result["concurrent_p99_ms"] = percentile(conc, 99)
        result["concurrent_throughput_rps"] = (
            len(conc) / (result["concurrent_wall_ms"] / 1000.0)
        )
        result["rss_per_resident_bytes"] = (
            (result["rss_residents_kib"] - result["rss_init_kib"]) * 1024 / args.residents
        )
        result["heap_per_resident_bytes"] = (
            (result.get("heap_residents_bytes", 0) - result.get("heap_init_bytes", 0))
            / args.residents
        )

    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out_dir = HERE / "results" / run_id
    out_dir.mkdir(parents=True, exist_ok=True)
    commit = subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True
    ).stdout.strip()
    environment = {
        "run_id": run_id,
        "commit": commit,
        "platform": platform.platform(),
        "python": platform.python_version(),
        "cpu_count": os.cpu_count(),
        "residents": args.residents,
        "sequential_turns": args.sequential_turns,
        "concurrent_turns": args.concurrent_turns,
        "concurrency": args.concurrency,
        "seed_delay_ms": SEED_DELAY_S * 1000,
        "turn_delay_ms": TURN_DELAY_S * 1000,
    }
    (out_dir / "results.json").write_text(
        json.dumps({"environment": environment, "results": results}, indent=2)
    )
    lines = [
        "# Differential benchmark results",
        "",
        f"Run `{run_id}`, commit `{commit}`, {environment['platform']}, "
        f"{args.residents} residents, turn provider delay 50 ms loopback.",
        "",
        "| Contender | Init (ms) | Create residents (ms) | RSS init (MiB) | "
        "RSS residents (MiB) | RSS/resident (B) | Heap/resident (B) | Peak RSS (MiB) | "
        "Seq p50/p95/p99 (ms) | Conc throughput (req/s) | Conc p95 (ms) |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |",
    ]
    for r in results:
        lines.append(
            f"| {r['contender']} | {r['init_ms']:.0f} | {r['create_residents_ms']:.0f} | "
            f"{r['rss_init_kib'] / 1024:.1f} | {r['rss_residents_kib'] / 1024:.1f} | "
            f"{r['rss_per_resident_bytes']:.0f} | {r['heap_per_resident_bytes']:.0f} | "
            f"{r['rss_peak_kib'] / 1024:.1f} | "
            f"{r['sequential_p50_ms']:.1f}/{r['sequential_p95_ms']:.1f}/"
            f"{r['sequential_p99_ms']:.1f} | {r['concurrent_throughput_rps']:.0f} | "
            f"{r['concurrent_p95_ms']:.1f} |"
        )
    (out_dir / "report.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    print(f"\nresults: {out_dir}")


if __name__ == "__main__":
    main()
