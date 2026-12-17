# Aitheron context budget and token counting

An Aitheron can declare a `context_budget`: a token limit for the messages
sent to the provider on each turn. Before a turn is sent, the Runtime counts
the system instructions, the retained history, and the new user message. When
the count exceeds the budget, it removes the oldest messages until the rest
fits. The first system message is always preserved, and an assistant message
that issued tool calls is removed together with the tool results that follow
it, so trimming never splits a tool-call/tool-result pair. Trimming only
affects what is sent on that turn; the retained history is unchanged, and
`max_aitheron_history_turns` still bounds how much history is kept.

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
