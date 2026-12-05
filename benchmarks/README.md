# Aither Runtime benchmark suite

Run one command to generate one Markdown report with the suite's sections:
machine/software, lifecycle, memory/resources, agents/scheduler, chat/streaming,
shim/interoperability, modules/extensions, and workload results. Sections
without a valid implemented measurement are explicitly marked as not measured.

The currently implemented workload compares three embedding clients against
one local Ollama model:

- Aither's C host and native shim.
- LangChain's `OllamaEmbeddings.embed_query`.
- Direct Python HTTPX as a client-overhead control.

The same run also executes Aither's Agent Registry and scheduler-prototype
scaling workloads with synthetic providers and writes their samples into the
same report. These Aither-specific results are not presented as LangChain
equivalents.

All clients use the same local `/api/embed` endpoint, model, input text, and
serial request order. The harness warms each path, randomizes client order per
sample, checks vector dimensions and hashes, records raw measurements, and
writes an environment snapshot and Markdown report. Aither is timed inside the
C host with `QueryPerformanceCounter`; Python clients use `perf_counter_ns`.

## Windows prerequisites

- Build Aither's native targets with `cmake --build .\build\native`.
- Have CMake, a C compiler, Python, Lua, and Ollama on `PATH`.
- Start Ollama and install the model to benchmark (default:
  `nomic-embed-text:latest`).
- Use an isolated Python environment for the pinned LangChain dependency:

```powershell
python -m venv "$env:TEMP\aither-bench"
& "$env:TEMP\aither-bench\Scripts\python.exe" -m pip install `
  -r .\benchmarks\requirements.txt
& "$env:TEMP\aither-bench\Scripts\python.exe" `
  .\benchmarks\run_benchmarks.py --wait-for-gpu-idle
```

By default, the run measures 100 samples after 5 warm-ups for each of 128,
1,024, and 4,096 character inputs. Use `--samples`, `--warmups`,
`--input-chars`, `--model`, or `--output-dir` to configure the run. Each run
produces exactly one `report.md`, with the measured embedding, lifecycle,
Agent Registry, scheduler, and isolated resource sections plus clearly
labeled unmeasured sections. `samples.csv`, `agents.csv`, `scheduler.csv`,
`resource_samples.csv`, `gpu_process_samples.csv`, and JSON files are
supporting data saved alongside it under `benchmarks/results/<run-id>/` by
default. `--output-dir` overrides that location. Generated results and local
Python bytecode are excluded from Git.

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

The current Aither embedding API is synchronous, so this harness deliberately
uses one outstanding request. It does not claim to measure same-Runtime
concurrency. Embedding results are warm steady-state latency, not cold model
startup or semantic-quality scores. Lifecycle setup phases are reported
independently and are not presented as equivalent cold-start numbers. Python
HTTP clients can reuse connections, while the current Aither HTTP
implementation closes each connection; that difference is part of the
measured real-world client paths and is called out in each report.

See [metric-matrix.md](metric-matrix.md) for which lifecycle, memory, agent,
scheduler, streaming, shim, system, and module metrics can be compared with
Python/LangChain and where the semantics differ.
