# LangChain + Ollama comparative benchmark

This benchmark mirrors the resident Aitheron capacity benchmark structure but
uses LangChain's `ChatOllama` against a local Ollama endpoint. It is intended
as a **comparative** workload to run alongside `benchmarks/aither/` so you can
compare the cost of sustaining many independent conversation sessions through
LangChain + Ollama against Aither's resident Aitherons.

## Structure

- `benchmark.py` — executable Python benchmark.
- `requirements.txt` — pinned Python dependencies.

## Workload profiles

| Profile | What each session receives |
|---------|----------------------------|
| `empty` | Session objects only; no chat turns. |
| `history_one_turn` | One completed chat turn per session. |
| `functional` | Two completed chat turns per session. |
| `operations` | Three completed chat turns per session. |

LangChain is stateless per request, so "resident" sessions are simulated
client-side: conversation history is kept in memory and re-sent on every turn.

## Usage

```powershell
# Create a virtual environment and install dependencies
python -m venv "$env:TEMP\aither-langchain-bench"
& "$env:TEMP\aither-langchain-bench\Scripts\python.exe" -m pip install `
  -r .\benchmarks\langchain\requirements.txt

# Run against a local Ollama endpoint
& "$env:TEMP\aither-langchain-bench\Scripts\python.exe" `
  .\benchmarks\langchain\benchmark.py 1000 functional `
  --ollama-url http://127.0.0.1:11434 --model llama3.2:latest

# Synthetic mode (no Ollama needed; measures client-side overhead only)
& "$env:TEMP\aither-langchain-bench\Scripts\python.exe" `
  .\benchmarks\langchain\benchmark.py 1000 functional --no-ollama
```

## Output

The script prints one CSV row per phase (`create`, `operation`, `cleanup`) to
stdout. Fields:

- `phase`, `scale`, `profile`, `path` (always `langchain`)
- `count`, `elapsed_seconds`, `ops_per_second`
- `success_count`, `failed_count`, `rejected_count`, `completed_count`
- `heap_delta_bytes` (process RSS delta for the phase)
- `p50_ms`, `p95_ms`, `p99_ms` (operation latency)
- `peak_rss_bytes`, `peak_private_bytes`

Use `--output json` for JSON output instead.

## Comparison with `benchmarks/aither/`

Run both benchmarks at the same scale and profile, then compare:

- `elapsed_seconds` and `ops_per_second` for creation and operation phases.
- `p50_ms` / `p95_ms` / `p99_ms` operation latency.
- `peak_rss_bytes` / `peak_private_bytes` memory footprint.
- `completed_count` to verify all accepted operations reached a terminal state.

The scales reached are machine-specific measurements, not universal guarantees.
