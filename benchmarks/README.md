# Aither Runtime benchmark suite

This directory contains benchmark workloads for the Aither Runtime. Each
subdirectory is an independent benchmark with its own scripts, reports, and
dependencies.

## Structure

| Directory | Purpose |
|-----------|---------|
| `aither/` | Resident Aitheron capacity benchmark. Direct Lua Runtime and C Shim paths. Deterministic synthetic provider. No real model inference. |
| `langchain/` | Comparative benchmark using LangChain's `ChatOllama` against a local Ollama endpoint. Python workload that simulates resident sessions client-side. |
| `legacy/` | Pre-existing benchmarks moved out of the root during reorganization (agent scale, scheduler scale, embedding/chat hosts, etc.). |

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

## Legacy benchmarks (`legacy/`)

Pre-existing benchmarks (`agent_scale.lua`, `scheduler_scale.lua`,
`run_benchmarks.py`, `test_capacity.py`, `test_chat_streaming.py`, C hosts,
etc.) were moved here during reorganization. They are preserved for reference
but are not part of the current resident-capacity benchmark focus.
