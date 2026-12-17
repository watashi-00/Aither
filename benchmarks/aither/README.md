# Aither resident Aitheron capacity benchmark

This directory contains the resident Aitheron capacity benchmark: how many
fully functional resident Aitherons the Lua Runtime sustains, measured with a
deterministic synthetic provider and no real model inference.

The previous unified benchmark runner (embedding/chat comparisons against
Ollama and LangChain, plus the `agent_scale.lua` resident and
`scheduler_scale.lua` scheduler workloads) was removed; historical numbers
from it are labeled as such in
[docs/performance.md](../../docs/performance.md) and
[docs/concurrency.md](../../docs/concurrency.md). The LangChain comparative
workload lives in [../langchain](../langchain/README.md).

## What it measures

The benchmark determines the maximum number of fully functional resident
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

## Capacity characterization

The `capacity/` subdirectory holds the operational characterization
harness (issue #186): process RSS, latency percentiles, throughput,
worker-pool saturation, overload backpressure, recovery, and
cancellation cost. It complements this resident-capacity benchmark,
which measures retained heap and the resident ceiling. See
[capacity/README.md](capacity/README.md).
