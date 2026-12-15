# Performance measurements

## Resident Aitherons

The following measurements were collected on Windows with Lua 5.5.1 using the
resident-capacity benchmark's predecessor workload (the since-removed
`agent_scale.lua`). They are kept as a historical baseline; re-measure with
the current runner below before comparing. A deterministic synthetic
provider avoids model latency and measures the Runtime's retained Lua heap after garbage collection.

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

Re-measure the matrix from the repository root with the current
resident-capacity runner (each scale runs in its own process; profiles
`empty`, `instructions`, and `history_one_turn` correspond to the scenarios
above):

```powershell
python .\benchmarks\aither\resident_capacity_orchestrator.py `
  --scales 1000 10000 20000 `
  --profiles empty instructions history_one_turn --paths lua
```

Output is written to `benchmarks/results/resident/<run-id>/` as
`results.json`, `results.csv`, and `report.md`, with `environment.json`
recording the machine and configuration.

These results measure Lua GC heap only. They exclude native allocations,
provider/model memory, and active network requests. Instructions are unique per
Aitheron and include its ID; the history case contains one short turn. This is a
reproducible baseline, not a supported capacity guarantee. The current
runner also records process memory by benchmark phase, but does not attribute
native bytes per Aitheron or provide a process-memory budget. Representative
long histories and end-to-end provider concurrency remain outside this baseline
and are tracked in [#62](https://github.com/watashi-00/Aither/issues/62).

See [concurrency and scale](concurrency.md) for the scheduler prototype's
separate synthetic baseline and measurement limits. The scheduler burst-queue
profile that used to be recorded alongside these numbers was part of the
removed unified runner; no current script reproduces it, so scheduler
figures in the concurrency guide are historical until a replacement lands.
End-to-end model benchmarks are described
in [benchmarks/README.md](../benchmarks/README.md); they are not cold-start
measurements.
## Java/JNI embedded capacity baseline

The following measurements were collected on Windows x86_64 with Lua 5.5.1,
JDK 17 (Temurin), and the Aither Java SDK embedded JNI Runtime. Each Aitheron
was created and a synchronous chat turn (chat) was executed against a
deterministic synthetic chat provider before the next resident was created,
representing a resident that is actively used rather than merely allocated.
The embedded Runtime was started with the default Lua state memory budget
(limits.max_memory_bytes = 67108864, 64 MiB).

| Scenario | Aitherons created | Aitherons fully functional | Limit reached |
|---|---:|---:|---:|
| One chat turn per resident (create + chat) | 150,000 | 98,082 | limit_exceeded: memory |

The embedded Runtime's host-tool dispatcher and Aitheron manager share the same
Lua state. Once the 64 MiB Lua state budget is exhausted, create_aitheron
returns limit_exceeded: memory. The exact ceiling varies with instruction
size, history length, and host configuration; 98,082 is the measured ceiling on
the CI-class Windows machine used, not a universal supported capacity.

Reproduce from the repository root:

`powershell
# Requires the bundled native build (build/native) and Java 17+.
cd sdks/aither-java
mvn -B -f runtime/pom.xml clean install
java --enable-native-access=ALL-UNNAMED 
  -cp "runtime\target\classes;runtime\target\test-classes" 
  CapacityProbe <target_aitheron_count> chat-each
`

The CapacityProbe harness lives under benchmark tooling and creates each
Aitheron, chats one turn, then proceeds to the next. It reports PASS when
every resident answers and FAIL with the count at which memory was
exhausted.

Do not treat 98,082 as a default limit or a cross-machine guarantee. It is a
machine-specific measurement of the embedded Runtime's Lua state on one Windows
x86_64 host with default limits.
