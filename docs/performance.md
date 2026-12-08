# Performance measurements

## Resident Aitherons

The following measurements were collected on Windows with Lua 5.5.1 using
`benchmarks/agent_scale.lua`. A deterministic synthetic provider avoids model
latency and measures the Runtime's retained Lua heap after garbage collection.

| Scenario | Aitherons | Retained Lua heap | Average per Aitheron |
| --- | ---: | ---: | ---: |
| Empty history, no instructions | 1,000 | 254.5 KiB | 261 B |
| Empty history, no instructions | 10,000 | 2,599.6 KiB | 266 B |
| Empty history, no instructions | 20,000 | 5,242.2 KiB | 268 B |
| Unique 256-character instructions | 1,000 | 537.3 KiB | 550 B |
| Unique 256-character instructions | 10,000 | 5,596.6 KiB | 573 B |
| Unique 256-character instructions | 20,000 | 11,247.0 KiB | 576 B |
| One short chat turn each | 1,000 | 483.7 KiB | 495 B |
| One short chat turn each | 10,000 | 5,187.7 KiB | 531 B |
| One short chat turn each | 20,000 | 10,429.0 KiB | 534 B |

Reproduce the matrix from the repository root after building the native
modules:

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
lua .\benchmarks\agent_scale.lua 1000 10000 20000
```

These results measure Lua GC heap only. They exclude native allocations,
provider/model memory, and active network requests. Instructions are unique per
Aitheron and include its ID; the history case contains one short turn. This is a
reproducible baseline, not a supported capacity guarantee. The unified runner
also samples process RSS/private bytes by benchmark phase, but does not attribute
native bytes per Aitheron or provide a process-memory budget. Representative
long histories and end-to-end provider concurrency remain outside this baseline
and are tracked in [#62](https://github.com/watashi-00/Aither/issues/62).

See [concurrency and scale](concurrency.md) for the scheduler prototype's
separate synthetic baseline and measurement limits. The unified runner now
records a burst-queue profile with deterministic virtual service delays,
queue-wait and completion-latency p50/p95/p99, CPU/simulated throughput, heap,
and machine metadata. Each run's `report.md`, `scheduler.csv`, and
`environment.json` are generated under the ignored results directory rather
than committed as portable results. End-to-end model benchmarks are described
in [benchmarks/README.md](../benchmarks/README.md); they are not cold-start
measurements.
