# Differential benchmark: Aither vs Spring AI vs LangChain

Reproducible Linux benchmark for issue #239. It compares what a Java or
Python developer would otherwise use, holding the provider constant.

Contenders, each in its own process:

- **Aither (Java SDK, built from this checkout)**: one Runtime, one
  resident Aitheron per conversation.
- **Spring AI 2.1.1**: `ChatClient` with `MessageChatMemoryAdvisor` over
  `InMemoryChatMemoryRepository`, one conversation id per resident.
  Per-resident system instructions are held by the application and sent
  on every turn, as a multi-tenant Spring AI application does.
- **LangChain4j 1.25.0**: one `MessageWindowChatMemory` per resident,
  system message held in the memory, full message list sent per turn.
- **LangChain (Python), langchain-core 1.9.6 / langchain-openai 1.8.11**:
  one `InMemoryChatMessageHistory` per resident plus the instructions,
  re-sent per turn. This is a different stack and runtime; it is included
  because many teams compare against LangChain, and resident-state cost
  and per-turn overhead remain comparable under the same fake provider.
  Read its absolute RSS as Python-process RSS, not as a JVM number.

## Workload

- 10,000 resident conversations. Each has unique 256-character system
  instructions and one seeded turn (short user message, fixed reply).
- Every contender talks to the same loopback OpenAI-compatible fake
  provider (`run.py` starts it). Seed turns wait 5 ms; measured turns
  wait a fixed 50 ms. No model inference, no TLS, no WAN.
- After residents are created and a GC barrier passes, the orchestrator
  samples process RSS from `/proc`. Then 200 sequential turns and 640
  concurrent turns at concurrency 64, spread across residents.
- Java contenders run with `-Xms256m -Xmx256m` (fixed heap, so RSS deltas are not heap-expansion artifacts) on JDK 21. Aither's worker
  pool is sized to the declared concurrency (64); the others use virtual
  threads (Java) or a 64-thread pool (Python) for the concurrent phase.

## Run

From the repository root, on Linux with JDK 21, Maven, CMake, a C
toolchain, OpenSSL development files, and Python 3:

```bash
python3 benchmarks/differential/run.py
```

This builds the native Runtime and the Aither Java jar from the
checkout, resolves Spring AI and LangChain4j with Maven, creates a venv
with LangChain, runs all four contenders, and writes
`results/<run-id>/results.json` plus `report.md`. Smaller or partial
runs: `--residents`, `--sequential-turns`, `--concurrent-turns`,
`--concurrency`, `--contenders aither,spring-ai`.

## What this does and does not prove

It measures resident-state cost (RSS delta per conversation), startup
and creation time, and per-turn overhead above a fixed 50 ms provider
delay, including HTTP client and framework work on loopback. It does
not measure model quality, hosted-provider latency or quotas, TLS,
streaming, tool calling, retrieval, persistence, or long histories.
Resident histories here are one turn; longer histories grow every
contender. Numbers are from the declared machine in `results.json`;
re-run before comparing across hardware.
