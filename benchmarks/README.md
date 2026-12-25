# Aither Runtime benchmark suite

This directory contains benchmark workloads for the Aither Runtime. Each
subdirectory is an independent benchmark with its own scripts, reports, and
dependencies.

## Structure

| Directory | Purpose |
|-----------|---------|
| `aither/` | Resident Aitheron capacity benchmark. Direct Lua Runtime and C Shim paths. Deterministic synthetic provider. No real model inference. |
| `aither/capacity/` | Capacity characterization: process RSS, latency percentiles, throughput, worker-pool saturation, overload, recovery, cancellation. Fake providers plus a controlled loopback provider. No real model inference. |
| `langchain/` | Comparative benchmark using LangChain's `ChatOllama` against a local Ollama endpoint. Python workload that simulates resident sessions client-side. |
| `retrieval/` | Minimum retrieval quality evaluation: versioned corpus, real Ollama embedding model, recall@k and MRR across chunking configurations. |
| `differential/` | Differential benchmark on Linux: Aither (Java) vs Spring AI vs LangChain4j vs LangChain (Python), 10,000 resident conversations against one loopback fake provider, process RSS and turn latency percentiles. |

## Resident Aitheron capacity benchmark (`aither/`)

Determines the maximum number of fully functional resident Aitherons supported
by the Lua Runtime. Each scale runs in an independent process through two
execution paths:

- `lua` — direct Lua Runtime.
- `cshim` — C Shim with its existing resource limits (not modified or bypassed).

Run a targeted matrix (each scale is a separate process):

```powershell
python .\benchmarks\aither\resident_capacity_orchestrator.py `
  --scales 20000 50000 --profiles functional --paths lua cshim
```

Output is written to `benchmarks/aither/results/resident/<run-id>/` as
`results.json`, `results.csv`, and `report.md`, together with
`environment.json` capturing machine metadata and configuration.

The scales reached are machine-specific measurements (tested capacity), not a
universal supported-capacity guarantee.

## LangChain comparative benchmark (`langchain/`)

Mirrors the resident capacity structure but uses LangChain's `ChatOllama`
against a local Ollama endpoint. Useful for comparing the cost of sustaining
many independent conversation sessions through LangChain + Ollama versus
Aither's resident Aitherons.

```powershell
python -m venv "$env:TEMP\aither-langchain-bench"
& "$env:TEMP\aither-langchain-bench\Scripts\python.exe" -m pip install `
  -r .\benchmarks\langchain\requirements.txt

& "$env:TEMP\aither-langchain-bench\Scripts\python.exe" `
  .\benchmarks\langchain\benchmark.py 1000 functional --no-ollama
```

See `benchmarks/langchain/README.md` for details.

## Capacity characterization (`aither/capacity/`)

Measures the Runtime operating envelope under load: RSS by resident
count, synchronous mixed-load cost (chat, streaming, host tools,
retrieval) against the fake providers, and worker-pool saturation,
overload backpressure, recovery, and cancellation against a controlled
loopback provider with constant delay.

```bash
python3 benchmarks/aither/capacity/capacity_benchmark.py
```

See `benchmarks/aither/capacity/README.md` for methodology and limits,
and [docs/performance.md](../docs/performance.md) for the published
baseline. There are no pass/fail thresholds; the manual
`capacity-benchmark` workflow runs it informationally.
