# Cross-SDK conformance matrix

One scenario file, two runners. `scenarios.json` defines deterministic
scenarios against the fake provider; the Java runner
(`sdks/aither-java/runtime/src/test/java/io/aither/sdk/runtime/ConformanceMatrixTest.java`)
and the JavaScript runner (`sdks/aither-js/tests/conformance.test.js`)
execute the same definitions and compare the normalized outcome: content,
finish reason, delta order, host tool call order, parsed structured
output, embedding shape, and error surface.

The matrix exists because SDK divergences used to surface in manual
testing: a whitespace-only stream delta crashed the Java mapper while
JavaScript accepted it, and a host tool timeout aborted the chat instead
of becoming a structured failure. Both are scenarios here now, so a
regression fails CI in the SDK that diverges. Completing the host tool
coverage also caught runtime bugs the unit tests had missed: an
Aitheron tool policy filtered which tools were offered to the provider
but was not enforced at execution time, duplicate tool call ids in one
provider response executed every handler, and a host tool result that
was not JSON-serializable aborted the chat with an SDK-specific
serialization error. All three are scenarios here now.

Coverage follows the host tool acceptance criteria: chat and Aitheron
host tools, agent runs (multi-step parallel batches with approval,
max steps, approval denial and timeout, tool retries, tool and token
budgets, provider errors, and Aitheron history commit), persisted
session history across Aitheron recreation,
allowed and denied tools, invalid schema, arguments, and results,
result size and tool step limits (at the Runtime defaults of 65536
bytes and 8 steps, and with configured non-default values),
unknown and duplicate call ids, callback failure, deadlines,
cancellation, and runtime close. History compaction and explicit
long-term memory are scenarios too: deterministic compaction keeps the
sent context within budget with the savings in the snapshot, and a
remembered fact is retrieved on a later turn without leaking into a
peer Aitheron with a different session id. Observability scenarios run
an Aitheron agent turn with memory retrieval and a host tool and assert
the same event trace in both SDKs: event order, one trace id, span
parentage, token totals, host-priced cost through the callback path,
cost absent (not zero) without a price table through the poll path,
and payload redaction of prompt, tool arguments, tool results, and
remembered facts.

Typed error scenarios cover every category the audit named:
invalid input, provider connection, provider auth, provider rate
limit, timeout, cancellation (as an agent run error; stream
cancellation itself surfaces the host AbortError or
CancellationException by design), tool step limit, persistence
failure against a real unreachable PostgreSQL session store, and
internal error. Scripted fake-provider error kinds mirror the
kinds the Runtime emits; the Lua provider and persistence tests
prove the Runtime classification itself, and the service HTTP
tests prove the standalone service returns the same code in its
error body.

Both runners already execute inside the existing SDK CI workflows
(`ci-java.yml` through Maven, `ci-js.yml` through
`npm test` and `bun test`); there is no separate conformance job to keep
in sync.

## Adding a scenario

1. Append an entry to `scenarios.json` with a unique `id` and a `kind`:
   `chat`, `stream`, `embed`, `cancel`, `lifecycle`, `aitheron`,
   `agent`, or `observability`. Multimodal and reasoning scenarios use
   typed content parts in `messages` (or an `aitheron` turn object),
   fake `reasoning` / `reasoning_deltas` / `provider_state` steps, and
   `content_parts`, `text_content`, and `reasoning_deltas` expectations.
2. Script the fake provider with `script` steps. A step carries
   `content`, `deltas`, `tool_calls`, `error`, `finish_reason`, or a
   match assertion, including `match_top_level_options` for provider
   options that must reach the provider at the top level of the call
   (the reasoning-option tool-loop scenario pins `think`).
   `match_contains` and `match_not_contains` check
   only the last message the provider receives, which for tool results
   is the most recent tool result, not the whole history;
   `match_history_contains` and `match_history_not_contains` check
   every message, which is how persisted history, compacted summaries,
   and memory isolation are proven.
3. An `aitheron` scenario may declare named chat providers with
   `chat_providers` (name to `{ model, script }`) and select one with
   `aitheron_provider`. Any scenario may set `max_tool_steps` or
   `max_tool_result_bytes` to run with configured tool limits instead
   of the Runtime defaults, or `runtime_token_counter` (a registered
   name or `{ "bytes_per_token": number }`) to configure the
   Runtime-level default token counter through the SDK.
4. Declare host tools with `tools`: `behavior` is `result`, `failure`
   (structured `code` and `message`), `sleep` (with `sleep_ms` and
   `timeout_ms` for the deadline path), `invalid_result` (a value that
   is not JSON-serializable in the host language), or `result_repeat`
   (with `repeat_count` and `repeat_suffix`, for the result size
   limit). A tool may set `input_schema`; the default accepts any
   object.
5. For `aitheron` scenarios, `stream_turns` consumes each turn through
   the Aitheron chat stream instead of the synchronous chat call, and
   `aitheron_tools` sets the Aitheron tool
   policy, and `session_store` or `session_store_config` (a full
   store configuration map, for example an unreachable PostgreSQL
   session store proving the persistence category), `session_id`,
   and `recreate_aitheron` exercise persisted history: the resident Aitheron is destroyed and
   recreated between turns with the same session id.
6. For `aitheron` scenarios, optionally set `aitheron` with
   `instructions`, `context_budget`, and `token_counter` (a registered
   name or `{ "bytes_per_token": number }`); `expect.prompt_tokens`
   checks the fake provider's synthetic prompt usage, which reflects
   the messages left after context trimming. The `aitheron` object may
   also declare `compaction` (`enabled`, `summarization`,
   `keep_recent_turns`) and `memory` (`enabled`, `write_policy`,
   `retrieve_limit`) in Runtime wire names; each runner maps them to
   its SDK form. Memory scenarios set `embedding_dimensions` (the fake
   embedding provider) and `vector_store` (for example `"memory"`),
   list facts under `remember` with `remember_after_turn` naming how
   many completed turns precede the writes (omit it to remember before
   the first turn), and may add a `peer_aitheron` (`name`,
   `session_id`, `turns`) that runs after the primary turns with the
   same `aitheron` options; set `max_resident_aitherons` when both
   stay resident.
7. An `agent` scenario declares run policy under `agent`
   (`max_steps`, `max_tool_calls`, `max_total_tokens`,
   `max_duration_ms`, `tool_retries`, `approval_tools`,
   `approval_timeout_ms`, `approval` as `approve` or `deny`, and
   `approval_never_resolves` for the timeout path, where the handler
   never answers so the timeout is the only possible outcome instead
   of a race between two real timers). With
   `aitherons_enabled` the run targets a resident Aitheron and an
   optional `followup` chat turn proves history commit. Set
   `parallel` when handler invocation order is nondeterministic; tool
   result and finished-event order stay deterministic and are asserted
   through `finished_tools`.
8. An `observability` scenario sets `collect` to `callback` or `poll`,
   optionally declares a host price table under `observability.prices`,
   remembers facts, and runs one Aitheron agent turn with `message`;
   `expect` pins `event_types` for the run trace, `total_tokens`,
   `provider_calls`, `tool_calls`, `cost_amount` (null when cost must
   be absent), and `redacted` markers that must not appear in any
   serialized event.
9. State the normalized expectation in `expect`: `content`,
   `finish_reason`, `model`, `prompt_tokens`, `deltas`, `tool_calls`,
   `parsed`,
   `error_contains` (the chat rejects), `typed_error` as
   `{ code, category, retryable }` (the structured error surface
   both SDKs must report for the same failure, asserted on the
   thrown error for chat and Aitheron scenarios and on the agent
   result error for agent scenarios, with no internal path or
   boundary prefix in the message), `stop_reason`, `steps`,
   `tool_call_count`, `error_code`, `finished_tools` (agent runs),
   `remember_id_prefix`, `context_snapshot` and
   `peer_context_snapshot` (exact subset match against the context
   usage snapshot, nested objects included), `context_event_types`
   and `peer_context_event_types` (the ordered snapshot event types),
   `peer_content`, or `create_error_contains`
   (Runtime creation rejects, for example on an invalid tool schema).
   Keep it to what both SDKs contractually expose; do not assert
   SDK-specific error classes.
10. If the runners disagree, that is the matrix working. Fix the SDK that
   diverges in the same change when the fix is small and safe. When it is
   not, open an issue and record the exception in the scenario with an
   `exceptions` entry naming the SDK, the observed behavior, and the
   issue, instead of weakening the comparison or deleting the scenario.

No live model, network, or wall-clock dependency beyond bounded tool
sleeps: the fake provider is the whole environment.
