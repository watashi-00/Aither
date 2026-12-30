local Aither = require("aither")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function tool_call(id, name, arguments)
    return { id = id, name = name, arguments = arguments or {} }
end

local function tool_step(calls, usage)
    return {
        model = "fake-model",
        finish_reason = "tool_calls",
        usage = usage,
        message = { role = "assistant", content = "", tool_calls = calls }
    }
end

local function text_step(content, usage)
    return {
        model = "fake-model",
        finish_reason = "stop",
        usage = usage,
        message = { role = "assistant", content = content }
    }
end

-- Scripted provider: each step is a response table, a function of the
-- received messages, or { error = value } to raise.
local function scripted_provider(steps)
    local provider = {
        supports_tools = true,
        supports_structured_output = true,
        calls = 0,
        received = {}
    }
    function provider:chat(messages, options)
        self.calls = self.calls + 1
        self.received[self.calls] = messages
        self.last_options = options
        local step = steps[self.calls]
        assert(step, "script exhausted at call " .. self.calls)
        if type(step) == "function" then
            return step(messages, options)
        end
        if step.error ~= nil then
            error(step.error, 0)
        end
        return step
    end
    return provider
end

local function make_runtime(provider, allow, extra)
    local config = {
        timeout = 5,
        chat_provider = provider,
        tools = { allow = allow }
    }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    local runtime = Aither.new(config)
    return runtime
end

local function register_echo(runtime, name, handler)
    runtime:register_tool({
        name = name,
        description = "Echo tool",
        input_schema = { type = "object" },
        handler = handler or function(arguments)
            return arguments.value or "ok"
        end,
        timeout = 1000
    })
end

-- Multi-step run completes with typed result, events, and transcript.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo", { value = "first" }) },
            { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 }),
        tool_step({ tool_call("c2", "echo", { value = "second" }) },
            { prompt_tokens = 20, completion_tokens = 2, total_tokens = 22 }),
        text_step("done", { prompt_tokens = 30, completion_tokens = 1, total_tokens = 31 })
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo")
    runtime:start()

    local events = {}
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        {
            max_steps = 4,
            on_event = function(event)
                events[#events + 1] = event.type
            end
        }
    )
    assert(result.stop_reason == "completed", result.stop_reason)
    assert(result.steps == 3)
    assert(result.tool_calls == 2)
    assert(result.response.message.content == "done")
    assert(result.error == nil)
    assert(result.usage.total_tokens == 65)
    assert(#result.tool_messages == 4)
    assert(result.messages[#result.messages].role == "tool")
    assert(provider.received[3][5].content == "second")
    assert(events[1] == "step_started")
    assert(events[#events] == "completed")
    -- Agent policy keys never reach the provider.
    assert(provider.last_options.max_steps == nil)
    assert(provider.last_options.options == nil
        or provider.last_options.options.max_steps == nil)
    runtime:stop()
end

-- A run with no tool calls completes in one step, even with no tools.
do
    local provider = scripted_provider({ text_step("plain") })
    local runtime = make_runtime(provider, {})
    runtime:start()
    local result = runtime:run_agent({ { role = "user", content = "hi" } })
    assert(result.stop_reason == "completed")
    assert(result.steps == 1)
    assert(result.tool_calls == 0)
    runtime:stop()
end

-- max_steps stops before the next provider call; executed tools stay
-- in the transcript and no final response is fabricated.
do
    local executed = 0
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo") }),
        tool_step({ tool_call("c2", "echo") }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo", function()
        executed = executed + 1
        return "again"
    end)
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "loop" } },
        { max_steps = 2 }
    )
    assert(result.stop_reason == "max_steps", result.stop_reason)
    assert(result.error.code == "max_steps_exceeded")
    assert(result.steps == 2)
    assert(result.tool_calls == 2)
    assert(executed == 2)
    assert(provider.calls == 2)
    assert(result.response == nil)
    assert(result.last_response.message.tool_calls ~= nil)
    runtime:stop()
end

-- Tool budget is atomic per batch: a batch that does not fit executes
-- nothing, including its first call.
do
    local executed = 0
    local provider = scripted_provider({
        tool_step({
            tool_call("c1", "echo"),
            tool_call("c2", "echo")
        }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo", function()
        executed = executed + 1
        return "ok"
    end)
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "both" } },
        { max_tool_calls = 1 }
    )
    assert(result.stop_reason == "tool_budget_exhausted", result.stop_reason)
    assert(result.error.code == "tool_budget_exhausted")
    assert(executed == 0)
    assert(result.tool_calls == 0)
    runtime:stop()
end

-- Approval denial stops the run before any tool in the batch runs.
do
    local executed = {}
    local provider = scripted_provider({
        tool_step({
            tool_call("c1", "safe"),
            tool_call("c2", "danger", { target = "prod" })
        }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "safe", "danger" })
    register_echo(runtime, "safe", function()
        executed.safe = true
        return "ok"
    end)
    register_echo(runtime, "danger", function()
        executed.danger = true
        return "boom"
    end)
    runtime:start()
    local seen
    local result = runtime:run_agent(
        { { role = "user", content = "do it" } },
        {
            approval = {
                tools = { "danger" },
                handler = function(request)
                    seen = request
                    return { approved = false, reason = "not on my watch" }
                end
            }
        }
    )
    assert(result.stop_reason == "approval_denied", result.stop_reason)
    assert(result.error.code == "approval_denied")
    assert(result.error.tool == "danger")
    assert(result.error.call_id == "c2")
    assert(result.error.message == "not on my watch")
    assert(executed.safe == nil and executed.danger == nil)
    assert(seen.name == "danger")
    assert(seen.arguments.target == "prod")
    assert(seen.step == 1)
    runtime:stop()
end

-- Approved tools run; a failing approval handler denies safely.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "danger") }),
        text_step("done")
    })
    local runtime = make_runtime(provider, { "danger" })
    register_echo(runtime, "danger")
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { approval = { tools = { "danger" }, handler = function() return true end } }
    )
    assert(result.stop_reason == "completed")
    runtime:stop()

    local provider2 = scripted_provider({
        tool_step({ tool_call("c1", "danger") }),
        text_step("never")
    })
    local runtime2 = make_runtime(provider2, { "danger" })
    register_echo(runtime2, "danger")
    runtime2:start()
    local denied = runtime2:run_agent(
        { { role = "user", content = "go" } },
        {
            approval = {
                tools = { "danger" },
                handler = function() error("ui exploded") end
            }
        }
    )
    assert(denied.stop_reason == "approval_denied")
    assert(denied.error.code == "approval_handler_error")
    runtime2:stop()
end

-- Tool execution failures retry within the per-tool budget, then the
-- structured error reaches the model.
do
    local attempts = 0
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "flaky") }),
        text_step("recovered")
    })
    local runtime = make_runtime(provider, { "flaky" })
    register_echo(runtime, "flaky", function()
        attempts = attempts + 1
        if attempts == 1 then
            error("transient")
        end
        return "fixed"
    end)
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { tool_retries = { flaky = 1 } }
    )
    assert(result.stop_reason == "completed")
    assert(attempts == 2)
    assert(result.tool_calls == 2)
    assert(provider.received[2][3].content == "fixed")
    runtime:stop()

    local attempts2 = 0
    local provider2 = scripted_provider({
        tool_step({ tool_call("c1", "flaky") }),
        function(messages)
            assert(messages[3].content == "tool_failed", messages[3].content)
            return text_step("gave up gracefully")
        end
    })
    local runtime2 = make_runtime(provider2, { "flaky" })
    register_echo(runtime2, "flaky", function()
        attempts2 = attempts2 + 1
        error("always")
    end)
    runtime2:start()
    local exhausted = runtime2:run_agent(
        { { role = "user", content = "go" } },
        { tool_retries = { flaky = 2 } }
    )
    assert(exhausted.stop_reason == "completed")
    assert(attempts2 == 3)
    assert(exhausted.tool_calls == 3)
    runtime2:stop()
end

-- Retries that do not fit the tool budget stop the run instead of
-- silently exceeding it.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "flaky") }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "flaky" })
    register_echo(runtime, "flaky", function() error("always") end)
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { max_tool_calls = 1, tool_retries = { flaky = 3 } }
    )
    assert(result.stop_reason == "tool_budget_exhausted", result.stop_reason)
    assert(result.tool_calls == 1)
    runtime:stop()
end

-- Invalid arguments and unavailable tools return to the model and are
-- never retried.
do
    local provider = scripted_provider({
        tool_step({
            tool_call("c1", "typed", { count = "wrong" }),
            tool_call("c2", "missing_tool")
        }),
        function(messages)
            assert(messages[3].content == "invalid_arguments", messages[3].content)
            assert(messages[4].content == "tool_not_available", messages[4].content)
            return text_step("understood")
        end
    })
    local runtime = make_runtime(provider, { "typed" })
    runtime:register_tool({
        name = "typed",
        description = "Typed",
        input_schema = {
            type = "object",
            properties = { count = { type = "integer" } },
            required = { "count" }
        },
        handler = function() return "ok" end,
        timeout = 1000
    })
    runtime:start()
    local result = runtime:run_agent({ { role = "user", content = "go" } })
    assert(result.stop_reason == "completed")
    assert(result.tool_calls == 2)
    runtime:stop()
end

-- Provider failure is a structured stop, with the provider error kind
-- preserved as the code.
do
    local Errors = require("aither.errors")
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo") }),
        { error = Errors.new("upstream_http", {
            message = "provider exploded", status = 503
        }) }
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo")
    runtime:start()
    local result = runtime:run_agent({ { role = "user", content = "go" } })
    assert(result.stop_reason == "provider_error", result.stop_reason)
    assert(result.error.code == "upstream_http")
    assert(result.error.message == "provider exploded")
    assert(result.steps == 2)
    assert(result.tool_calls == 1)
    runtime:stop()
end

-- Token budget stops before executing the step's tools; missing usage
-- fails explicitly instead of guessing.
do
    local executed = 0
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo") },
            { prompt_tokens = 90, completion_tokens = 20, total_tokens = 110 }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo", function()
        executed = executed + 1
        return "ok"
    end)
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { max_total_tokens = 100 }
    )
    assert(result.stop_reason == "token_budget_exhausted", result.stop_reason)
    assert(executed == 0)
    runtime:stop()

    local provider2 = scripted_provider({ text_step("no usage") })
    local runtime2 = make_runtime(provider2, {})
    runtime2:start()
    local missing = runtime2:run_agent(
        { { role = "user", content = "go" } },
        { max_total_tokens = 100 }
    )
    assert(missing.stop_reason == "provider_error")
    assert(missing.error.code == "usage_unavailable")
    runtime2:stop()
end

-- Structured output composes with the loop and repairs consume steps.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo", { value = "18" }) }),
        text_step("not json"),
        text_step('{"temperature":18}')
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo")
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "weather as json" } },
        {
            max_steps = 4,
            response_format = {
                type = "json_schema",
                schema = {
                    type = "object",
                    properties = { temperature = { type = "number" } },
                    required = { "temperature" }
                }
            }
        }
    )
    assert(result.stop_reason == "completed", result.stop_reason)
    assert(result.steps == 3)
    assert(result.response.parsed.temperature == 18)
    runtime:stop()
end

-- Invalid policy fails fast before any provider call.
do
    local provider = scripted_provider({ text_step("never") })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo")
    runtime:start()
    local messages = { { role = "user", content = "go" } }
    assert_error(function()
        runtime:run_agent(messages, { max_steps = 0 })
    end, "max_steps")
    assert_error(function()
        runtime:run_agent(messages, { max_tool_calls = -1 })
    end, "max_tool_calls")
    assert_error(function()
        runtime:run_agent(messages, {
            approval = { tools = { "nope" }, handler = function() return true end }
        })
    end, "not an allowed tool")
    assert_error(function()
        runtime:run_agent(messages, { tool_retries = { echo = 99 } })
    end, "tool_retries.echo")
    assert_error(function()
        runtime:run_agent(messages, { approval = { tools = { "echo" } } })
    end, "approval.handler")
    assert(provider.calls == 0)
    runtime:stop()
end

-- Host tools dispatch as one batch through the stream; results
-- submitted out of order still append in call order, and finished
-- events are deterministic.
do
    local provider = scripted_provider({
        tool_step({
            tool_call("c1", "host_a"),
            tool_call("c2", "host_b")
        }),
        function(messages)
            assert(messages[3].tool_call_id == "c1", messages[3].tool_call_id)
            assert(messages[3].content == "A")
            assert(messages[4].tool_call_id == "c2")
            assert(messages[4].content == "B")
            return text_step("both done")
        end
    })
    local runtime = Aither.new({
        timeout = 5,
        chat_provider = provider,
        tools = {
            allow = { "host_a", "host_b" },
            host = {
                { name = "host_a", input_schema = { type = "object" } },
                { name = "host_b", input_schema = { type = "object" } }
            }
        }
    })
    runtime:start()

    -- The synchronous form refuses host tools, like chat.
    local sync_provider = scripted_provider({
        tool_step({ tool_call("c1", "host_a") })
    })
    local sync_runtime = Aither.new({
        timeout = 5,
        chat_provider = sync_provider,
        tools = {
            allow = { "host_a" },
            host = {
                { name = "host_a", input_schema = { type = "object" } }
            }
        }
    })
    sync_runtime:start()
    assert_error(function()
        sync_runtime:run_agent({ { role = "user", content = "go" } })
    end, "host_tool_requires_stream")
    sync_runtime:stop()

    local stream = runtime:agent_stream({ { role = "user", content = "go" } })
    local types = {}
    local finished = {}
    local terminal
    while true do
        local event = stream:next()
        assert(event, "stream ended early")
        types[#types + 1] = event.type
        if event.type == "tool_calls_requested" then
            assert(#event.calls == 2)
            assert(event.calls[1].id == "c1")
            assert(event.calls[2].id == "c2")
            -- Submit in reverse completion order.
            stream:submit_tool_result("c2", { ok = true, result = "B" })
            stream:submit_tool_result("c1", { ok = true, result = "A" })
        elseif event.type == "tool_call_finished" then
            finished[#finished + 1] = event.id
            assert(event.ok == true)
        elseif event.type == "completed" or event.type == "stopped" then
            terminal = event
            break
        end
    end
    assert(terminal.type == "completed")
    assert(terminal.result.stop_reason == "completed")
    assert(terminal.result.tool_calls == 2)
    assert(finished[1] == "c1" and finished[2] == "c2")
    assert(types[1] == "step_started")
    stream:close()
    runtime:stop()
end

-- Approval through the stream: a late decision is a denial and the
-- tool never runs.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "host_a") }),
        text_step("never")
    })
    local runtime = Aither.new({
        timeout = 5,
        chat_provider = provider,
        tools = {
            allow = { "host_a" },
            host = {
                { name = "host_a", input_schema = { type = "object" } }
            }
        }
    })
    runtime:start()
    local stream = runtime:agent_stream(
        { { role = "user", content = "go" } },
        { approval = { tools = { "host_a" }, timeout_ms = 30 } }
    )
    local terminal
    while true do
        local event = stream:next()
        assert(event, "stream ended early")
        if event.type == "approval_requested" then
            assert(#event.approvals == 1)
            assert(event.approvals[1].timeout_ms == 30)
            -- Busy-wait past the approval deadline on the monotonic
            -- clock the Runtime itself uses.
            local native = require("aither.transport.native")
            local deadline = native.monotonic_ms() + 60
            while native.monotonic_ms() < deadline do
            end
            stream:submit_tool_approval("c1", true)
        elseif event.type == "tool_calls_requested" then
            error("tool dispatched after approval timeout")
        elseif event.type == "completed" or event.type == "stopped" then
            terminal = event
            break
        end
    end
    assert(terminal.type == "stopped")
    assert(terminal.result.stop_reason == "approval_denied")
    assert(terminal.result.error.code == "approval_timeout")
    assert(terminal.result.tool_calls == 0)
    stream:close()
    runtime:stop()
end

-- Aitheron runs commit history only on completion; a stopped run
-- leaves the resident history untouched and frees the Aitheron.
do
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo", { value = "18C" }) }),
        text_step("It is 18C."),
        tool_step({ tool_call("c2", "echo") }),
        tool_step({ tool_call("c3", "echo") }),
        text_step("Earlier it was 18C.")
    })
    local runtime = make_runtime(provider, { "echo" }, {
        aitherons_enabled = true,
        max_resident_aitherons = 1
    })
    register_echo(runtime, "echo")
    runtime:start()
    local id = runtime:create_aitheron({
        name = "npc",
        instructions = "Answer briefly.",
        tools = { "echo" }
    })
    local result = runtime:aitheron_run_agent(
        id, { role = "user", content = "weather?" }, { max_steps = 3 }
    )
    assert(result.stop_reason == "completed")
    local stopped = runtime:aitheron_run_agent(
        id, { role = "user", content = "loop" }, { max_steps = 1 }
    )
    assert(stopped.stop_reason == "max_steps")
    local response = runtime:aitheron_chat(
        id, { role = "user", content = "what was it?" }
    )
    assert(response.message.content == "Earlier it was 18C.")
    -- History holds the completed turn plus this chat turn; the stopped
    -- run's user message and tool calls are absent.
    local history_messages = provider.received[5]
    for _, message in ipairs(history_messages) do
        assert(message.content ~= "loop", "stopped run leaked into history")
    end
    runtime:destroy_aitheron(id)
    runtime:stop()
end

-- Deadline: a provider step that consumes the run budget stops the
-- run with deadline_exceeded instead of starting another step.
do
    local native = require("aither.transport.native")
    local provider = scripted_provider({
        function()
            local deadline = native.monotonic_ms() + 80
            while native.monotonic_ms() < deadline do
            end
            return tool_step({ tool_call("c1", "echo") })
        end,
        text_step("never")
    })
    local runtime = make_runtime(provider, { "echo" })
    register_echo(runtime, "echo")
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { max_duration_ms = 30 }
    )
    assert(result.stop_reason == "deadline_exceeded", result.stop_reason)
    assert(result.error.code == "deadline_exceeded")
    assert(result.tool_calls == 0)
    runtime:stop()
end

-- step_started is delivered before the provider call it names, on both
-- the stream and the synchronous form.
do
    local provider = scripted_provider({ text_step("one"), text_step("two") })
    local runtime = make_runtime(provider, {})
    runtime:start()
    local stream = runtime:agent_stream({ { role = "user", content = "hi" } })
    local first = stream:next()
    assert(first.type == "step_started")
    assert(provider.calls == 0,
        "provider called before step_started was delivered")
    stream:close()

    local calls_at_step_started = nil
    local result = runtime:run_agent(
        { { role = "user", content = "hi" } },
        { on_event = function(event)
            if event.type == "step_started" then
                calls_at_step_started = provider.calls
            end
        end }
    )
    assert(result.stop_reason == "completed")
    assert(calls_at_step_started == 0,
        "on_event saw step_started after the provider call")
    runtime:stop()
end

-- A throwing on_event observer never fails the run or destroys a
-- terminal result that already exists.
do
    local provider = scripted_provider({ text_step("one"), text_step("two") })
    local runtime = make_runtime(provider, {})
    runtime:start()
    local result = runtime:run_agent(
        { { role = "user", content = "hi" } },
        { on_event = function(event)
            if event.type == "completed" then
                error("observer boom")
            end
        end }
    )
    assert(result.stop_reason == "completed")
    assert(result.response.message.content == "one")
    local result2 = runtime:run_agent(
        { { role = "user", content = "hi" } },
        { on_event = function()
            error("observer boom")
        end }
    )
    assert(result2.stop_reason == "completed")
    assert(result2.response.message.content == "two")
    runtime:stop()
end

-- The synchronous approval handler is bounded by the approval
-- timeout: a handler that busy-waits past it is interrupted, denied
-- as approval_timeout, and the tool never executes.
do
    local native = require("aither.transport.native")
    local provider = scripted_provider({
        tool_step({ tool_call("c1", "echo") }),
        text_step("never")
    })
    local runtime = make_runtime(provider, { "echo" })
    local executed = false
    register_echo(runtime, "echo", function()
        executed = true
        return "done"
    end)
    runtime:start()
    local started = native.monotonic_ms()
    local result = runtime:run_agent(
        { { role = "user", content = "go" } },
        { approval = {
            tools = { "echo" },
            timeout_ms = 50,
            handler = function()
                local until_ms = native.monotonic_ms() + 5000
                while native.monotonic_ms() < until_ms do
                end
                return true
            end
        } }
    )
    local elapsed = native.monotonic_ms() - started
    assert(elapsed < 2000,
        "approval handler held the run for " .. elapsed .. "ms")
    assert(result.stop_reason == "approval_denied", result.stop_reason)
    assert(result.error.code == "approval_timeout", result.error.code)
    assert(not executed)
    runtime:stop()
end

print("Agent loop tests passed")
