local FakeChat = require("aither.providers.fake.chat")
local FakeEmbeddings = require("aither.providers.fake.embeddings")
local HostBootstrap = require("aither.host.bootstrap")
local Errors = require("aither.errors")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
    return err
end

local function user(content)
    return { { role = "user", content = content } }
end

-- Scripted responses are consumed in order and are deterministic.
do
    local fake = FakeChat.new({
        script = {
            { content = "first" },
            { content = "second", finish_reason = "length" }
        }
    })
    local first = fake:chat(user("one"), {})
    assert(first.message.content == "first")
    assert(first.model == "fake-model")
    assert(first.finish_reason == "stop")
    assert(first.usage.prompt_tokens == 3)
    assert(first.usage.completion_tokens == 5)
    assert(first.usage.total_tokens == 8)
    local second = fake:chat(user("two"), {})
    assert(second.message.content == "second")
    assert(second.finish_reason == "length")
    assert(fake:call_count() == 2)
    assert(fake.calls[1].messages[1].content == "one")

    -- Exhaustion is an explicit failure, never a silent empty response.
    local err = assert_error(function()
        fake:chat(user("three"), {})
    end, "script exhausted")
    assert(Errors.is(err, "provider"))

    fake:reset()
    assert(fake:call_count() == 0)
    assert(fake:chat(user("one"), {}).message.content == "first")
end

-- repeat_last keeps answering with the final step.
do
    local fake = FakeChat.new({
        on_exhausted = "repeat_last",
        script = { { content = "again" } }
    })
    assert(fake:chat(user("a"), {}).message.content == "again")
    assert(fake:chat(user("b"), {}).message.content == "again")
end

-- match_contains fails loudly when the script drifts from the conversation.
do
    local fake = FakeChat.new({
        script = { { content = "ok", match_contains = "expected" } }
    })
    assert_error(function()
        fake:chat(user("something else"), {})
    end, "expected the last message to contain 'expected'")
end

-- match_not_contains, match_history_contains, and
-- match_history_not_contains cover truncation, persisted-history, and
-- isolation assertions that the last message alone cannot prove.
do
    local fake = FakeChat.new({
        script = {
            { content = "ok", match_not_contains = "TAIL" },
            { content = "ok", match_history_contains = "earlier" },
            { content = "ok", match_history_not_contains = "secret" }
        }
    })
    assert(fake:chat(user("truncated result"), {}).message.content == "ok")
    assert(fake:chat({
        { role = "user", content = "earlier turn" },
        { role = "assistant", content = "noted" },
        { role = "user", content = "next" }
    }, {}).message.content == "ok")
    assert(fake:chat({
        { role = "user", content = "earlier turn" },
        { role = "user", content = "next" }
    }, {}).message.content == "ok")

    local drifted = FakeChat.new({
        script = { { content = "ok", match_not_contains = "TAIL" } }
    })
    assert_error(function()
        drifted:chat(user("result with TAIL"), {})
    end, "expected the last message not to contain 'TAIL'")

    local missing = FakeChat.new({
        script = { { content = "ok", match_history_contains = "earlier" } }
    })
    assert_error(function()
        missing:chat(user("only turn"), {})
    end, "expected some message to contain 'earlier'")

    local leaked = FakeChat.new({
        script = {
            { content = "ok", match_history_not_contains = "secret" }
        }
    })
    assert_error(function()
        leaked:chat({
            { role = "system", content = "secret fact" },
            { role = "user", content = "next" }
        }, {})
    end, "expected no message to contain 'secret'")
end

-- Configuration validation is explicit.
do
    assert_error(function()
        FakeChat.new({})
    end, "exactly one of script, replay, or replay_path")
    assert_error(function()
        FakeChat.new({ script = { { content = "x" } }, replay = {} })
    end, "exactly one of script, replay, or replay_path")
    assert_error(function()
        FakeChat.new({ script = {} })
    end, "non-empty dense array")
    assert_error(function()
        FakeChat.new({ script = { { bogus = true } } })
    end, "unsupported option 'bogus'")
    assert_error(function()
        FakeChat.new({ script = { { content = "x" } }, api_key = "nope" })
    end, "does not support option 'api_key'")
    assert_error(function()
        FakeChat.new({
            script = { { content = "x", error = "boom" } }
        })
    end, "error steps cannot also carry content")
end

-- Agent loop: scripted tool call, tool result, final answer, zero network.
do
    local runtime = HostBootstrap({
        timeout = 5,
        tools = { allow = { "get_time" } },
        chat = {
            provider = "fake",
            script = {
                {
                    content = "",
                    tool_calls = {
                        { name = "get_time", arguments = { zone = "UTC" } }
                    }
                },
                {
                    content = "the time is 12:00 UTC",
                    match_contains = "12:00 UTC"
                }
            }
        }
    })
    runtime:register_tool({
        name = "get_time",
        description = "Get a time",
        input_schema = {
            type = "object",
            properties = { zone = { type = "string" } },
            required = { "zone" }
        },
        handler = function(arguments)
            assert(arguments.zone == "UTC")
            return "12:00 UTC"
        end,
        timeout = 1000
    })
    runtime:start()
    local response = runtime:chat(user("what time is it?"))
    assert(response.message.content == "the time is 12:00 UTC")
    local events = runtime:tool_events()
    assert(events[1].type == "tool_call_started")
    assert(events[1].name == "get_time")
    assert(events[1].id == "fake-call-1-1")
    assert(events[2].type == "tool_call_finished")
    assert(events[2].ok == true)
    runtime:stop()
end

-- Streaming: scripted deltas, delta_size splitting, tool-call completion.
do
    local fake = FakeChat.new({
        script = {
            { deltas = { "Hel", "lo" }, content = "Hello" },
            { content = "Hello world", delta_size = 5 },
            {
                content = "",
                tool_calls = { { name = "noop", arguments = {} } }
            }
        }
    })

    local function collect(stream)
        local deltas = {}
        while true do
            local event = stream:next()
            if event == nil then
                error("stream ended before completion")
            end
            if event.type == "delta" then
                deltas[#deltas + 1] = event.content
            else
                assert(event.type == "completed")
                assert(stream:next() == nil)
                return deltas, event.response
            end
        end
    end

    local deltas, response = collect(fake:chat_stream(user("hi"), {}))
    assert(#deltas == 2 and deltas[1] == "Hel" and deltas[2] == "lo")
    assert(response.message.content == "Hello")

    deltas, response = collect(fake:chat_stream(user("hi"), {}))
    assert(#deltas == 3)
    assert(table.concat(deltas) == "Hello world")

    deltas, response = collect(fake:chat_stream(user("hi"), {}))
    assert(#deltas == 0)
    assert(response.finish_reason == "tool_calls")
    assert(response.message.tool_calls[1].id == "fake-call-3-1")
end

-- Streaming through the Runtime tool loop.
do
    local runtime = HostBootstrap({
        timeout = 5,
        tools = { allow = { "get_time" } },
        chat = {
            provider = "fake",
            script = {
                {
                    content = "",
                    tool_calls = {
                        { name = "get_time", arguments = { zone = "UTC" } }
                    }
                },
                { deltas = { "12:", "00" }, content = "12:00" }
            }
        }
    })
    runtime:register_tool({
        name = "get_time",
        description = "Get a time",
        input_schema = {
            type = "object",
            properties = { zone = { type = "string" } },
            required = { "zone" }
        },
        handler = function()
            return "12:00 UTC"
        end,
        timeout = 1000
    })
    runtime:start()
    local stream = runtime:chat_stream(user("time?"))
    local seen = {}
    while true do
        local event = stream:next()
        if event == nil then
            break
        end
        seen[#seen + 1] = event.type
        if event.type == "completed" then
            assert(event.response.message.content == "12:00")
        end
    end
    assert(seen[1] == "tool_call_started")
    assert(seen[2] == "tool_call_finished")
    assert(seen[3] == "delta")
    assert(seen[4] == "delta")
    assert(seen[5] == "completed")
    runtime:stop()
end

-- Scripted errors keep their kind/status/retryable fields.
do
    local fake = FakeChat.new({
        script = {
            {
                error = {
                    message = "bad request",
                    kind = "upstream_http",
                    status = 400,
                    retryable = false
                }
            },
            { error = "plain failure" }
        }
    })
    local err = assert_error(function()
        fake:chat(user("hi"), {})
    end, "bad request")
    assert(Errors.is(err, "upstream_http"))
    assert(err.status == 400)
    assert(err.retryable == false)
    err = assert_error(function()
        fake:chat(user("hi"), {})
    end, "plain failure")
    assert(Errors.is(err, "provider"))
end

-- Retry: a retryable scripted error consumes one step per attempt and the
-- shared policy drives backoff and on_retry, exactly like HTTP providers.
do
    local sleeps = {}
    local clock = 0
    local fake = FakeChat.new({
        sleep_ms = function(milliseconds)
            sleeps[#sleeps + 1] = milliseconds
            clock = clock + milliseconds
        end,
        monotonic_ms = function()
            return clock
        end,
        script = {
            {
                error = {
                    message = "rate limited",
                    kind = "upstream_http",
                    status = 429,
                    retryable = true,
                    retry_after = 2
                }
            },
            {
                error = {
                    message = "unavailable",
                    kind = "upstream_http",
                    status = 503,
                    retryable = true
                }
            },
            { content = "recovered" }
        }
    })
    local retries = {}
    local response = fake:chat(user("hi"), {
        retry_max_attempts = 3,
        retry_base_delay = 1,
        total_timeout = 60,
        on_retry = function(attempt, delay_ms)
            retries[#retries + 1] = { attempt, delay_ms }
        end
    })
    assert(response.message.content == "recovered")
    assert(fake:call_count() == 3)
    -- Retry-After wins for the first failure; exponential backoff for the
    -- second (base 1s * 2^1).
    assert(sleeps[1] == 2000, tostring(sleeps[1]))
    assert(sleeps[2] == 2000, tostring(sleeps[2]))
    assert(retries[1][1] == 1 and retries[2][1] == 2)
end

-- Streaming retries only before the first delta.
do
    local clock = 0
    local fake = FakeChat.new({
        sleep_ms = function(milliseconds)
            clock = clock + milliseconds
        end,
        monotonic_ms = function()
            return clock
        end,
        script = {
            {
                error = {
                    message = "unavailable",
                    kind = "upstream_http",
                    status = 503,
                    retryable = true
                }
            },
            { deltas = { "ok" }, content = "ok" },
            {
                deltas = { "partial" },
                error = {
                    message = "mid-stream failure",
                    kind = "upstream_http",
                    status = 503,
                    retryable = true
                }
            },
            { content = "must not be consumed by retry" }
        }
    })
    local options = {
        retry_max_attempts = 3,
        retry_base_delay = 1,
        total_timeout = 60
    }
    local stream = fake:chat_stream(user("hi"), options)
    assert(stream:next().content == "ok")
    assert(stream:next().type == "completed")
    assert(fake:call_count() == 2)

    stream = fake:chat_stream(user("hi"), options)
    assert(stream:next().content == "partial")
    assert_error(function()
        stream:next()
    end, "mid-stream failure")
    assert(fake:call_count() == 3)
    assert(fake:chat(user("hi"), {}).message.content
        == "must not be consumed by retry")
end

-- Simulated latency goes through the injected sleep.
do
    local sleeps = {}
    local fake = FakeChat.new({
        latency_ms = 10,
        sleep_ms = function(milliseconds)
            sleeps[#sleeps + 1] = milliseconds
        end,
        script = {
            { content = "default latency" },
            { content = "step latency", latency_ms = 250 }
        }
    })
    fake:chat(user("hi"), {})
    fake:chat(user("hi"), {})
    assert(sleeps[1] == 10 and sleeps[2] == 250)
end

-- Structured output scenarios run through the Runtime repair loop.
do
    local runtime = HostBootstrap({
        timeout = 5,
        chat = {
            provider = "fake",
            script = {
                { content = "not json" },
                { content = '{"answer":"hi"}' }
            }
        }
    })
    runtime:start()
    local response = runtime:chat(user("answer as json"), {
        response_format = {
            type = "json_schema",
            schema = {
                type = "object",
                properties = { answer = { type = "string" } },
                required = { "answer" }
            }
        }
    })
    assert(response.parsed.answer == "hi")
    runtime:stop()
end

-- Deterministic embeddings: same text, same unit vector, every time.
do
    local embeddings = FakeEmbeddings.new({ dimensions = 8 })
    local first = embeddings:embed("hello")
    local second = embeddings:embed("hello")
    assert(first.model == "fake-embedding-model")
    assert(first.dimensions == 8)
    assert(#first.vector == 8)
    local norm = 0
    for index = 1, 8 do
        assert(first.vector[index] == second.vector[index])
        norm = norm + first.vector[index] ^ 2
    end
    assert(math.abs(norm - 1) < 1e-9)
    local batch = embeddings:embed_many({ "a", "b" })
    assert(#batch == 2 and #batch[1].vector == 8)
    assert_error(function()
        FakeEmbeddings.new({ dimensions = 0 })
    end, "dimensions must be a positive integer")
end

-- Retrieval plumbing against fake embeddings and the memory vector store.
do
    local runtime = HostBootstrap({
        timeout = 5,
        embedding = { provider = "fake", dimensions = 8 },
        vector_store = { provider = "memory" }
    })
    runtime:start()
    local indexed = runtime:index_documents({
        { id = "doc-1", text = "deterministic testing" }
    })
    assert(indexed == 1)
    local results = runtime:retrieve("deterministic testing", { limit = 1 })
    assert(#results >= 1)
    runtime:stop()
end

print("Fake provider tests passed")
