# Aitheron context budget, compaction, memory, and token counting

An Aitheron can declare a `context_budget`: a token limit for the messages
sent to the provider on each turn. Before a turn is sent, the Runtime counts
the system instructions, the retained history, and the new user message. When
the count exceeds the budget, it removes the oldest messages until the rest
fits. The first system message is always preserved, and an assistant message
that issued tool calls is removed together with the tool results that follow
it, so trimming never splits a tool-call/tool-result pair. Trimming only
affects what is sent on that turn; the retained history is unchanged, and
`max_aitheron_history_turns` still bounds how much history is kept. When
history compaction is enabled (below), crossing the budget compacts older
turns into a summary instead of silently discarding them.

Counting also feeds usage accounting: when the provider reports
`prompt_tokens`/`completion_tokens`, those numbers are accumulated as the
Aitheron's `context_usage`; when it reports no usage, the counted estimate
of the sent messages plus the response is accumulated instead.

The Runtime does not embed a model tokenizer. How tokens are counted is
configurable, because the right counter depends on the model behind the
provider. An Aitheron already selects its provider (and, through
`provider_options`, its model), so the counter is configured at the same two
levels:

- Runtime level: `token_counter` in the Runtime configuration is the default
  for every Aitheron.
- Aitheron level: `token_counter` in the Aitheron configuration overrides
  the Runtime default for that Aitheron, which is how two Aitherons on
  different models count with different tokenizers.

## History compaction

An Aitheron can opt in to history compaction, which requires a
`context_budget` because crossing that budget is the trigger:

```lua
local id = runtime:create_aitheron({
    name = "support",
    instructions = "You are a support agent.",
    context_budget = 32000,
    compaction = {
        enabled = true,               -- default when the table is present
        summarization = "provider",   -- "provider" | "deterministic" | "off"
        keep_recent_turns = 4         -- recent turns kept verbatim
    }
})
```

Before a turn is sent, the Runtime counts instructions, any existing
compacted summary, any retrieved memory block, retained history, and the
new user message. When the count exceeds the budget and history holds
more than `keep_recent_turns` turns, the older turns are compacted: they
leave the in-memory history and are replaced by a summary sent as a
system block after the instructions, while the recent turns stay
verbatim. A turn is a user message plus the assistant and tool messages
that follow it, so compaction never splits a tool-call/tool-result pair.
The summary block is capped at half the budget. After compaction a final
deterministic trim still guarantees the sent context fits the budget:
oldest history units are removed first, then the memory block, then the
summary block. Only instructions plus the new user message can remain
over budget, as with plain trimming.

Summarization modes:

- `"provider"` (default) asks the Aitheron's own chat provider to
  summarize the compacted turns, including the previous summary when one
  exists. It is a direct synchronous provider call made while preparing
  the turn: it does not run the tool loop and does not fire chat hooks.
  When the provider call fails, or returns an empty or non-text summary,
  compaction falls back to the deterministic summary and records the
  failure. Compaction therefore never depends on the provider being
  reachable, and a long session stays within budget either way. When the
  summarization call reports usage, it is accumulated into
  `context_usage` like any other provider spend, so the reported
  compaction savings do not hide the summarization cost.
- `"deterministic"` builds an extractive summary locally: the previous
  summary plus one collapsed line per compacted message, dropping the
  oldest lines until the block fits its cap. No provider call is made.
- `"off"` drops the older turns without adding to the summary. An
  existing summary from earlier turns is kept.

The summary is resident state of the Aitheron. It is not written to a
SessionStore: the store still holds the original turns, so a session
reloaded from a SessionStore compacts them again instead of loading a
persisted summary. `clear_aitheron_history` clears the summary together
with the history. Without compaction enabled, budget trimming behaves
exactly as described above.

In scheduled executions (concurrency configured), provider summarization
is not available because it would block the owner thread while the
provider runs on a worker transport. Compaction degrades to the
deterministic summary there and records the fallback.

## Long-term memory

An Aitheron can opt in to long-term memory backed by the Runtime
VectorStore. Enabled memory requires a stable `session_id` (the memory
namespace), a configured `vector_store` that honors metadata filters
(`supports_metadata_filter`), and a configured `embedding_provider`;
missing prerequisites fail Aitheron creation, including as a per-item
error in batch creation.

```lua
local HostBootstrap = require("aither.host.bootstrap")

local runtime = HostBootstrap({
    aitherons_enabled = true,
    chat = { provider = "ollama", model = "llama3.2" },
    embedding = { provider = "ollama", model = "nomic-embed-text" },
    vector_store = { provider = "memory" }
})
runtime:start()

local id = runtime:create_aitheron({
    name = "support",
    session_id = "user-42",
    memory = {
        enabled = true,              -- default when the table is present
        write_policy = "explicit",   -- "explicit" | "off"
        retrieve_limit = 5           -- facts retrieved per turn
    }
})

local document_id = runtime:aitheron_remember(
    id, "The customer deploys on Friday afternoons")
```

Memory is only ever written explicitly through
`runtime:aitheron_remember(id, text)`, which returns the deterministic
document ID (`aither-memory:<session_id>:<content hash>`). Remembering
the same fact again upserts the same document instead of duplicating it.
Chat turns are never remembered silently. With `write_policy = "off"`,
remember calls are refused while retrieval of previously written facts
still works; with memory disabled or not configured, remember calls
fail. Indexing failures propagate as structured retrieval errors.

Facts are indexed in the VectorStore with metadata
`aither_memory_namespace = <session_id>` and `aither_memory = true`.
Before each turn, the Runtime retrieves up to `retrieve_limit` facts
relevant to the user message, always with that metadata filter, and
rechecks every result against the namespace before injecting it, so a
store that ignores its filter still cannot leak another Aitheron's
memory. Retrieved facts are sent as a bounded system block after the
instructions and any compacted summary. The block counts against
`context_budget` when one is set and is capped at a quarter of it,
dropping the least relevant facts first; without a budget a fixed
character cap bounds it. A later Aitheron with the same `session_id`,
including in a new Runtime over the same store, recovers the facts;
destroying an Aitheron or clearing its history does not delete memory.

Retrieval failure (for example the embedding provider is down) degrades
the turn to no memory block instead of failing the chat. The degradation
is recorded in the accounting snapshot and event list described below,
never silent. In scheduled executions memory retrieval is likewise
unavailable, because the synchronous embedding and search would block
the owner thread, and degrades the same recorded way.

## Compaction and memory accounting

`runtime:aitheron_context_usage(id)` additionally returns:

- `compaction` and `memory`: the normalized configuration, or nil when
  not declared.
- `compaction_stats`: `count`, `turns_compacted`, accumulated
  `tokens_before`, `tokens_after`, and `tokens_saved` across compactions,
  the most recent compaction as `last_tokens_before`,
  `last_tokens_after`, and `last_tokens_saved`, and
  `summarization_failures` (provider summarizations that fell back).
  Token counts use the Aitheron's configured counter and measure the
  assembled context before compaction against what was actually sent.
- `memory_stats`: `writes`, `retrievals`, `retrieved` facts injected,
  `retrieval_failures`, and `last_retrieved`.
- `context_events`: the most recent compaction and memory events,
  bounded to 32. A `compaction` event carries `summarization` (the
  effective mode), `requested_summarization`, `fallback`,
  `fallback_error` when it fell back, `turns_compacted`,
  `tokens_before`, `tokens_after`, and `tokens_saved`. Memory events are
  `memory_write` (with `document_id`), `memory_retrieval` (with
  `retrieved` and `dropped`, the results rejected by the namespace
  recheck), and `memory_retrieval_failed` (with `error`).

These Lua Runtime surfaces are the shared semantics. The Java and
JavaScript SDKs expose the same policies: Java through
`AitheronCompactionConfig` and `AitheronMemoryConfig` on
`AitheronConfig` (builder `compaction(...)` and `memory(...)`),
JavaScript through the `compaction` (`enabled`, `summarization`,
`keepRecentTurns`) and `memory` (`enabled`, `writePolicy`,
`retrieveLimit`) fields of `AitheronConfiguration`. Declaring a policy
enables it unless `enabled` is explicitly false in both SDKs, and
local validation mirrors the Runtime prerequisites: enabled compaction
requires a context budget and enabled memory requires a stable
session ID. The explicit write is `Aitheron.remember(text)` in Java
and `aitheron.remember(text)` in JavaScript, resolving to the same
deterministic document ID. Both SDKs return the accounting fields
above from `contextUsageSnapshot()`, with `compaction` and `memory`
absent when the policy was not declared.

## Counter forms

A token counter spec is one of:

| Form | Meaning |
| --- | --- |
| Lua function `fun(text) -> number` | Host or extension code counts one text string. This is the form that wraps a real tokenizer. |
| String | Name of a counter registered with `runtime:register_token_counter(name, fn)` before `runtime:start()`. |
| `{ bytes_per_token = number }` | Fixed byte ratio: `ceil(#text / bytes_per_token)`. |

The counter receives each text separately: message roles, string content,
text blocks of structured content, tool call names, and tool call arguments
(JSON-encoded). Non-text content blocks are not counted. The return value
must be a finite, non-negative number; it is rounded up. Counters run
synchronously on the Runtime owner thread during the turn, so they must be
fast and must not block or call back into the Runtime.

```lua
local runtime = Aither.new({
    aitherons_enabled = true,
    token_counter = "acme-tokenizer", -- Runtime-level default, by name
    -- ...
})
runtime:load_extension("/path/to/tokenizer-extension/manifest.lua")
runtime:start()

local id = runtime:create_aitheron({
    name = "support",
    instructions = "You are a support agent.",
    context_budget = 32000,
    token_counter = function(text) -- per-Aitheron override, direct function
        return my_tokenizer.count(text)
    end
})
```

Misconfiguration fails early and explicitly: an invalid spec is rejected by
config validation or Aitheron creation, an unknown Runtime-level counter
name fails `runtime:start()` (when Aitherons are enabled), and an unknown
per-Aitheron name fails creation, including as a per-item error in batch
creation. Registration follows the provider and tool registries: names use
the same registry naming rules, duplicates are rejected, and registration
after start is frozen.

## Plugging in a real tokenizer through an extension

Extensions register counters during initialization, before the host starts
the Runtime. The extension owns the tokenizer implementation (pure Lua, a
bundled native module, or a binding to a tokenizer library); the Runtime
only calls the registered function.

```lua
-- extension entry point
return {
    initialize = function(runtime)
        local tokenizer = require("acme.tokenizer") -- extension-owned code
        runtime:register_token_counter("acme-tokenizer", function(text)
            return tokenizer.count(text)
        end)
        return {}
    end
}
```

The host then selects `"acme-tokenizer"` as the Runtime default or per
Aitheron. Because selection is by name, the Java and JavaScript SDKs expose
the same choice (`TokenCounter.named(...)` / `tokenCounter: "acme-tokenizer"`)
even though a Java or JavaScript function cannot cross the native boundary.
Both SDKs also expose the fixed-ratio form
(`TokenCounter.bytesPerToken(3)` / `tokenCounter: { bytesPerToken: 3 }`) and
a Runtime-level default (builder `tokenCounter(...)` in Java,
`token_counter` in the JavaScript host configuration).

## Fallback estimate

When no counter is configured, the Runtime estimates from the text itself:

- ASCII bytes count at roughly one token per four bytes, the historical
  ratio, which matches English prose in common BPE vocabularies.
- Each non-ASCII UTF-8 codepoint counts as one token. Scripts such as CJK,
  Cyrillic, and Arabic tokenize far denser than four bytes per token (a CJK
  character is three UTF-8 bytes and commonly around one token), so the
  plain byte ratio undercounts them. Undercounting is the dangerous
  direction: the context silently exceeds the provider limit and the
  provider rejects the request. Overcounting only trims history earlier
  than strictly necessary.

The estimate is still an estimate. Dense ASCII content such as code, JSON,
or minified text can tokenize above one token per four bytes, chat template
framing tokens are not counted, and the budget covers the prompt, not the
completion. Leave headroom in `context_budget`, or configure a counter when
the bound has to be tight.

## Counter failures

A configured counter that raises an error or returns an invalid count (not a
finite, non-negative number) never fails the chat turn. Counting falls back
to the estimate for the rest of that turn, the failure is recorded on the
Aitheron, and the next turn retries the counter. This keeps a broken
tokenizer from taking down chat while making the degradation observable:
`runtime:aitheron_context_usage(id)` returns `token_counter` (the configured
counter's `kind`, plus `name` or `bytes_per_token` when applicable),
`token_counter_errors` (how many turns fell back), and
`token_counter_last_error` (the most recent failure message). The Java and
JavaScript SDKs expose the same snapshot through `contextUsageSnapshot()`.

## Compatibility

Configurations without a token counter keep the previous behavior for ASCII
text. Two estimate changes apply to everyone: non-ASCII codepoints now count
as one token each instead of sharing the four-byte ratio, and tool call
names and arguments are now counted instead of ignored. Both changes only
increase estimates for content the old heuristic undercounted, so an
existing budget may trim earlier than before for non-ASCII or tool-heavy
histories. The standalone HTTP service does not expose Aitherons, so it is
unaffected.
