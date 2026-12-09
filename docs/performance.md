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
