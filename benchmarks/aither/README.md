# Aither Runtime benchmark suite

Run one command to generate one Markdown report with the suite's sections:
machine/software, lifecycle, memory/resources, agents/scheduler, chat/streaming,
shim/interoperability, modules/extensions, and workload results. Sections
without a valid implemented measurement are explicitly marked as not measured.

The suite compares three embedding clients against one Ollama model:

- Aither's C host and native shim.
- LangChain's `OllamaEmbeddings.embed_query`.
- Direct Python HTTPX as a client-overhead control.

It also compares three serial chat-streaming paths against a local Ollama chat
model:

- Aither's Runtime chat stream through the C shim host.
- LangChain's `ChatOllama.stream`.
- Direct Python HTTPX consuming Ollama's NDJSON stream.

The same run also executes Aither's Agent Registry and scheduler-prototype
scaling workloads with synthetic providers and writes their samples into the
same report. These Aither-specific results are not presented as LangChain
equivalents.

Capacity profiles keep resident state and scheduled work separate. The
`agent_scale.lua` workload measures empty residents, residents with instructions,
and residents with one completed history turn at the requested counts. The
`scheduler_scale.lua` workload submits a burst with a configurable active limit
and queue multiplier (default 2), then drives a deterministic fake transport
with 8–18 ms virtual service delays. It reports accepted/completed work,
peak active/queued counts, simulated throughput, queue-wait and completion
latency p50/p95/p99, Lua heap, and scheduler/driver CPU throughput. These are
synthetic scheduler measurements, not provider or socket concurrency.

Each workload uses the same endpoint, model, input, and serial request order
for all three clients. The harness warms each path, randomizes client order per
sample, checks embedding dimensions and hashes, and records raw measurements.
Chat uses matched prompt, temperature, seed, and output limit. Streaming
chunks are not guaranteed to be individual tokens, so the report calls their
interval and rate metrics inter-delta latency and deltas per second. Aither is
timed inside its C hosts with `QueryPerformanceCounter`; Python clients use
`perf_counter_ns`.

## Windows prerequisites

- Build Aither's native targets with `cmake --build .\build\native`.
- Have CMake, a C compiler, Python, Lua, and Ollama on `PATH`.
- Start Ollama and install the models to benchmark (defaults:
  `nomic-embed-text:latest` and `llama3.2:latest`).
- Use an isolated Python environment for the pinned LangChain dependency:

```powershell
python -m venv "$env:TEMP\aither-bench"
& "$env:TEMP\aither-bench\Scripts\python.exe" -m pip install `
  -r .\benchmarks\requirements.txt
& "$env:TEMP\aither-bench\Scripts\python.exe" `
  .\benchmarks\run_benchmarks.py --wait-for-gpu-idle
```

The GPU-free integration checks use a local fake Ollama endpoint and exercise
both native hosts, LangChain, HTTPX, and report generation:

```powershell
& "$env:TEMP\aither-bench\Scripts\python.exe" `
  -m unittest discover -s benchmarks -p "test_*.py"
```

By default, the run measures 100 samples after 5 warm-ups for each of 128,
1,024, and 4,096 character inputs. Use `--samples`, `--warmups`,
`--input-chars`, `--model`, or `--output-dir` to configure the run. Each run
produces exactly one `report.md`, with the measured embedding, lifecycle,
chat-streaming, Agent Registry, scheduler, and isolated resource sections plus
clearly labeled unmeasured sections. `samples.csv`, `chat_streams.csv`,
`agents.csv`, `scheduler.csv`,
`resource_samples.csv`, `gpu_process_samples.csv`, and JSON files are
supporting data saved alongside it under `benchmarks/results/<run-id>/` by
default. `--output-dir` overrides that location. `--chat-model`,
`--chat-samples`, `--chat-warmups`, `--chat-max-tokens`, and `--ollama-url`
configure the streaming workload; defaults are 20 samples, 2 warm-ups, and a
64-token output limit. Generated results and local Python bytecode are
excluded from Git.

Use `--agent-counts 1000 10000 20000` and
`--scheduler-capacities 1 16 64 256 1024 10000 20000` to select the scale
matrix. `--scheduler-queue-multiplier` controls queued slots per active slot;
the total admitted burst must stay within the Runtime's 65,536 pending-event
bound. Each report records these settings and the measured machine metadata.

`--wait-for-gpu-idle` waits until NVIDIA GPU utilization and total system CPU
both stay at or below 10% for 60 seconds (up to 15 minutes) before capturing
the baseline. Adjust the GPU/CPU thresholds, stable period, and timeout with
the `--gpu-idle-*` and `--system-cpu-idle-threshold-percent` options.

Resource samples separate the benchmark Python process, native Aither host,
Lua workload processes, and Ollama. CPU, RSS, private bytes, and thread peaks
are reported by process group and phase; the residual system CPU estimate and
available RAM expose unrelated system load. Windows GPU Engine and Process
Memory counters attribute GPU activity/memory by PID when available; NVIDIA
device totals are recorded separately. The runner also waits for a quiet
baseline and records GPU activity throughout the run.
`gpu_process_samples.csv` includes the sampled PID, process name, group,
adapter LUIDs, engine types, and dedicated/shared memory counters.

The current Aither embedding API is synchronous, so embedding requests and chat
streams are measured serially; this does not measure same-Runtime concurrency.
Embedding results are warm steady-state latency, not cold model startup or
semantic-quality scores. Lifecycle setup phases are reported independently
and are not presented as equivalent cold-start numbers. Python HTTP clients
can reuse connections, while the current Aither HTTP implementation closes
each connection; that difference is part of the measured real-world client
paths and is called out in each report.

See [metric-matrix.md](metric-matrix.md) for which lifecycle, memory, agent,
scheduler, streaming, shim, system, and module metrics can be compared with
Python/LangChain and where the semantics differ.

## Resident Aitheron capacity benchmark

A separate benchmark determines the maximum number of fully functional resident
Aitherons supported by the Lua Runtime. It does not modify Runtime behavior, C
Shim limits, or SDK behavior, and each scale runs in its own process.

Two execution paths are measured independently and reported separately:

- `lua` — direct Lua Runtime (`benchmarks/aither/resident_capacity.lua`)
- `cshim` — the C Shim with its existing memory and instruction budgets
  (`benchmarks/aither/resident_capacity_host.c`, built as
  `aither_resident_capacity_host`)

Workload profiles: `empty`, `instructions`, `history_one_turn`, `functional`,
`operations`. Each resident gets a unique id/name/instructions, an independent
conversation history, at least one completed synthetic chat turn, and (for the
functional profiles) a second operation confirming the resident remains
functional. State isolation is verified by sampling retained histories.

Run a targeted matrix (each scale is a separate process):

```powershell
python .\benchmarks\aither\resident_capacity_orchestrator.py `
  --scales 20000 50000 100000 --profiles functional --paths lua cshim
```

Custom scales are supported via `--scales`; output is written to
`benchmarks/results/resident/<run-id>/` as `results.json`, `results.csv`, and
`report.md`, together with `environment.json` capturing machine metadata and
configuration. Results describe tested capacity on the measured machine only,
not a universal supported-capacity guarantee.
