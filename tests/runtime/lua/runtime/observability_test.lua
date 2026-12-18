local Aither = require("aither")
local JSON = require("aither.codecs.json")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error, got none")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function fake_runtime(extra, script)
    local config = {
        debug = false,
        timeout = 30,
        total_timeout = 30,
        provider_configs = {
            chat = {
                provider = "fake",
                model = "fake-model",
                script = script or { { content = "hello" } }
            },
            embedding = { provider = "fake", dimensions = 4 },
            vector_store = { provider = "memory" }
        }
    }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    local runtime = Aither.new(config)
    return runtime
end

local function event_types(events)
    local types = {}
    for index, event in ipairs(events) do
        types[index] = event.type .. "/" .. tostring(event.operation)
    end
    return table.concat(types, ",")
end

------------------------------------------------------------------------
-- Agent run trace: provider, tool, step, and run spans correlate, usage
-- is reported per call and aggregated, cost comes from the host price
-- table, and payloads are redacted by default.
------------------------------------------------------------------------
do
    local runtime = fake_runtime({
        observability = {
            prices = {
                currency = "USD",
                models = { {
                    provider = "fake",
                    model = "fake-model",
                    prompt_per_million = 2000,
                    completion_per_million = 4000
                } }
            }
        },
        tools = { allow = { "get_time" } }
    }, {
        {
            content = "",
            tool_calls = { {
                id = "call-1",
                name = "get_time",
                arguments = { zone = "SECRET_ZONE" }
            } },
            usage = {
                prompt_tokens = 1000,
                completion_tokens = 500,
                total_tokens = 1500
            }
        },
        {
            content = "done",
            usage = {
                prompt_tokens = 1000,
                completion_tokens = 500,
                total_tokens = 1500
            }
        }
    })
    runtime:register_tool({
        name = "get_time",
        description = "time",
        input_schema = { type = "object" },
        handler = function()
            return "SECRET_RESULT"
        end
    })
    runtime:start()
    local result = runtime:run_agent({
        { role = "user", content = "SECRET_PROMPT" }
    })
    assert(result.stop_reason == "completed")
    local events, dropped = runtime:poll_events()
    assert(dropped == 0)
    assert(event_types(events)
        == "provider/chat,tool/tool_call,agent_step/step,"
            .. "provider/chat,agent_step/step,agent_run/run",
        event_types(events))
    local trace_id = events[1].trace_id
    for _, event in ipairs(events) do
        assert(event.trace_id == trace_id, "one trace per run")
        assert(event.span_id ~= nil, "every span has an id")
        assert(event.payload == nil, "payloads redacted by default")
    end
    assert(events[1].parent_span_id == events[3].span_id,
        "provider call is a child of its step")
    assert(events[2].parent_span_id == events[3].span_id,
        "tool call is a child of its step")
    assert(events[3].parent_span_id == events[6].span_id,
        "step is a child of the run")
    assert(events[1].provider == "fake")
    assert(events[1].model == "fake-model")
    assert(events[1].usage.total_tokens == 1500)
    assert(events[1].cost.amount == 4)
    assert(events[1].cost.currency == "USD")
    assert(events[2].tool_name == "get_time")
    assert(events[6].stop_reason == "completed")
    assert(events[6].usage.total_tokens == 3000)
    local encoded = JSON.encode(events)
    assert(not encoded:find("SECRET", 1, true),
        "no prompt, argument, or result leaks into events")

    local snapshot = runtime:usage_snapshot()
    assert(snapshot.pricing_configured == true)
    assert(snapshot.totals.provider_calls == 2)
    assert(snapshot.totals.tool_calls == 1)
    assert(snapshot.totals.agent_runs == 1)
    assert(snapshot.totals.agent_steps == 2)
    assert(snapshot.totals.prompt_tokens == 2000)
    assert(snapshot.totals.completion_tokens == 1000)
    assert(snapshot.totals.total_tokens == 3000)
    assert(snapshot.totals.cost.amount == 8)
    assert(snapshot.totals.cost.currency == "USD")
    assert(#snapshot.by_provider_model == 1)
    assert(snapshot.by_provider_model[1].provider == "fake")
    assert(snapshot.by_provider_model[1].cost.amount == 8)
    runtime:stop()
end

------------------------------------------------------------------------
-- Without a price table cost is absent, not zero. Plain chat and chat
-- streams emit provider events; closing a stream early is a cancelled
-- span, and a provider failure carries a stable error code.
------------------------------------------------------------------------
do
    local runtime = fake_runtime({}, {
        {
            content = "plain",
            usage = { prompt_tokens = 10, completion_tokens = 5 }
        },
        { deltas = { "a", "b" }, content = "ab" },
        { deltas = { "x", "y" }, content = "xy" },
        { error = { message = "rate limited", status = 429 } }
    })
    runtime:start()
    runtime:chat({ { role = "user", content = "hi" } })
    local stream = runtime:chat_stream({ { role = "user", content = "hi" } })
    local completed
    while true do
        local event = stream:next()
        if event == nil then
            break
        end
        if event.type == "completed" then
            completed = event
        end
    end
    assert(completed ~= nil)
    local cancelled = runtime:chat_stream({
        { role = "user", content = "hi" }
    })
    cancelled:next()
    cancelled:close()
    assert_error(function()
        runtime:chat({ { role = "user", content = "hi" } })
    end, "rate limited")

    local events = runtime:poll_events()
    assert(#events == 4, event_types(events))
    assert(events[1].operation == "chat")
    assert(events[1].cost == nil, "no price table, no cost")
    assert(events[1].usage.total_tokens == nil,
        "unreported usage fields stay absent")
    assert(events[2].operation == "chat_stream")
    assert(events[2].outcome == "success")
    assert(events[3].operation == "chat_stream")
    assert(events[3].outcome == "cancelled")
    assert(events[3].error_code == "cancelled")
    assert(events[4].outcome == "error")
    assert(events[4].error_code ~= nil)
    local snapshot = runtime:usage_snapshot()
    assert(snapshot.pricing_configured == false)
    assert(snapshot.totals.cost == nil, "absent cost, not zero")
    assert(snapshot.totals.total_tokens
        == snapshot.totals.prompt_tokens
            + snapshot.totals.completion_tokens,
        "total derives from reported prompt and completion")
    assert(snapshot.totals.errors == 2)
    runtime:stop()
end

------------------------------------------------------------------------
-- Retrieval and embedding spans correlate, and an Aitheron memory turn
-- keeps retrieval, provider, and tool spans in one trace with
-- per-Aitheron aggregation.
------------------------------------------------------------------------
do
    local runtime = fake_runtime({
        aitherons_enabled = true,
        tools = { allow = { "get_time" } }
    }, {
        {
            content = "",
            tool_calls = { {
                id = "call-1",
                name = "get_time",
                arguments = {}
            } },
            usage = { prompt_tokens = 100, completion_tokens = 50 }
        },
        {
            content = "remembered",
            usage = { prompt_tokens = 100, completion_tokens = 50 }
        }
    })
    runtime:register_tool({
        name = "get_time",
        description = "time",
        input_schema = { type = "object" },
        handler = function()
            return "noon"
        end
    })
    runtime:start()
    local aitheron_id = runtime:create_aitheron({
        name = "observer",
        session_id = "observer-session",
        memory = { enabled = true }
    })
    runtime:aitheron_remember(aitheron_id, "the deploy window is friday")
    runtime:poll_events()
    local result = runtime:aitheron_run_agent(aitheron_id, {
        role = "user",
        content = "when is the deploy window"
    })
    assert(result.stop_reason == "completed")
    local events = runtime:poll_events()
    local types = event_types(events)
    assert(types:find("embedding/embedding", 1, true), types)
    assert(types:find("retrieval/retrieve", 1, true), types)
    assert(types:find("tool/tool_call", 1, true), types)
    local trace_id = events[1].trace_id
    for _, event in ipairs(events) do
        assert(event.trace_id == trace_id,
            "memory retrieval and the run share one trace: " .. types)
        assert(event.aitheron_id == aitheron_id)
    end
    local snapshot = runtime:usage_snapshot()
    assert(#snapshot.by_aitheron == 1)
    assert(snapshot.by_aitheron[1].aitheron_id == aitheron_id)
    assert(snapshot.by_aitheron[1].provider_calls == 2)
    assert(snapshot.by_aitheron[1].total_tokens == 300)
    local context = runtime:aitheron_context_usage(aitheron_id)
    assert(context.usage ~= nil, "context snapshot carries usage")
    assert(context.usage.total_tokens == 300)
    assert(context.usage.cost == nil)
    runtime:stop()
end

------------------------------------------------------------------------
-- Opt-in payload capture is bounded; a throwing callback never fails
-- the turn and cannot mutate the buffered event; the buffer drops the
-- oldest events past its cap and reports the gap.
------------------------------------------------------------------------
do
    local runtime = fake_runtime({
        observability = {
            include_payloads = true,
            max_events = 2
        }
    }, {
        { content = string.rep("r", 5000) },
        { content = "second" },
        { content = "third" }
    })
    local received = 0
    runtime:use_event(function(event)
        received = received + 1
        event.outcome = "mutated"
        error("exporter exploded")
    end)
    runtime:start()
    local response = runtime:chat({
        { role = "user", content = string.rep("p", 5000) }
    })
    assert(response.message.content == string.rep("r", 5000),
        "callback failure does not fail the turn")
    runtime:chat({ { role = "user", content = "hi" } })
    runtime:chat({ { role = "user", content = "hi" } })
    assert(received == 3)
    local events, dropped = runtime:poll_events()
    assert(#events == 2, "buffer is capped")
    assert(dropped == 1, "overflow is reported")
    assert(events[1].outcome == "success",
        "callback mutation does not reach the buffered event")
    local snapshot = runtime:usage_snapshot()
    assert(snapshot.dropped_events == 1)
    assert(snapshot.callback_errors == 3)
    runtime:stop()

    local payload_runtime = fake_runtime({
        observability = { include_payloads = true }
    }, {
        { content = string.rep("r", 5000) }
    })
    payload_runtime:start()
    payload_runtime:chat({
        { role = "user", content = string.rep("p", 5000) }
    })
    local payload_events = payload_runtime:poll_events()
    assert(payload_events[1].payload ~= nil)
    assert(#payload_events[1].payload.messages[1].content <= 515,
        "captured payload strings are truncated")
    assert(#payload_events[1].payload.response_content <= 515)
    payload_runtime:stop()
end

------------------------------------------------------------------------
-- Disabled observability emits nothing; invalid configuration fails at
-- creation instead of silently mispricing.
------------------------------------------------------------------------
do
    local runtime = fake_runtime({
        observability = { enabled = false }
    })
    runtime:start()
    runtime:chat({ { role = "user", content = "hi" } })
    assert(#runtime:poll_events() == 0)
    assert(runtime:usage_snapshot().enabled == false)
    runtime:stop()

    assert_error(function()
        fake_runtime({
            observability = { prices = { currency = "USD", models = {} } }
        })
    end, "observability.prices.models")
    assert_error(function()
        fake_runtime({
            observability = {
                prices = {
                    currency = "USD",
                    models = {
                        {
                            model = "m",
                            prompt_per_million = 1,
                            completion_per_million = 1
                        },
                        {
                            model = "m",
                            prompt_per_million = 2,
                            completion_per_million = 2
                        }
                    }
                }
            }
        })
    end, "duplicates")
    assert_error(function()
        fake_runtime({
            events = { max_events = 10 },
            observability = { max_events = 11 }
        })
    end, "must agree")
    assert_error(function()
        fake_runtime({ observability = { surprise = true } })
    end, "unsupported option")
end

------------------------------------------------------------------------
-- The per-Aitheron context usage history is capped while the cumulative
-- total stays exact.
------------------------------------------------------------------------
do
    local script = {}
    for index = 1, 130 do
        script[index] = {
            content = "reply",
            usage = { prompt_tokens = 1, completion_tokens = 1 }
        }
    end
    local runtime = fake_runtime({ aitherons_enabled = true }, script)
    runtime:start()
    local aitheron_id = runtime:create_aitheron({ name = "chatty" })
    for _ = 1, 130 do
        runtime:aitheron_chat(aitheron_id, {
            role = "user",
            content = "hi"
        })
    end
    local context = runtime:aitheron_context_usage(aitheron_id)
    assert(context.context_usage == 260)
    assert(#context.context_usage_history == 128)
    assert(context.context_usage_history[128].total_usage == 260)
    runtime:stop()
end

print("observability_test: ok")
