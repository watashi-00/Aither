local now_ms = 0
local monotonic_tick = 0
local next_native_id = 0
local cancellations = {}
local pool = {
    submit = function()
        next_native_id = next_native_id + 1
        return next_native_id
    end,
    cancel = function(_, id)
        cancellations[id] = true
        return true
    end,
    poll = function()
        local events = {}
        for id in pairs(cancellations) do
            events[#events + 1] = {
                id = id,
                type = "cancelled"
            }
            cancellations[id] = nil
        end
        return events
    end,
    stats = function()
        return {
            workers_busy = 0,
            pool_queued = 0,
            queue_wait_ms = {
                average = 0,
                maximum = 0,
                samples = 0
            }
        }
    end,
    close = function() end
}

package.preload["aither.transport._native"] = function()
    return {
        monotonic_ms = function()
            monotonic_tick = monotonic_tick + 1
            return monotonic_tick
        end,
        new_worker_pool = function()
            return pool
        end
    }
end

local Aither = require("aither")

local function completed_stream(response)
    local returned = false
    return {
        next = function()
            if returned then
                return nil
            end
            returned = true
            return {
                type = "completed",
                response = response
            }
        end,
        close = function() end
    }
end

local second_request_started = false
local second_request_closed = false
local cancellation_provider_calls = 0
local cancellation_provider = {
    supports_tools = true,
    supports_worker_transport = true,
    chat = function()
        error("Scheduled tool loops must use provider streaming")
    end,
    chat_stream = function(_, _, options)
        cancellation_provider_calls = cancellation_provider_calls + 1
        if cancellation_provider_calls == 1 then
            return completed_stream({
                model = "async-test",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "async-call", name = "lookup", arguments = {} }
                    }
                }
            })
        end

        second_request_started = true
        local channel = options._aither_transport.open_tcp(
            "provider.test",
            80,
            1000,
            1000,
            nil,
            1024
        )
        channel:send("GET /pending HTTP/1.1\r\n\r\n")
        return {
            next = function()
                channel:receive(1)
                return { type = "delta", content = "unexpected" }
            end,
            close = function()
                second_request_closed = true
                channel:close()
            end
        }
    end
}

local cancellation_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 2,
    total_timeout = 2,
    chat_provider = cancellation_provider,
    tools = { allow = { "lookup" } },
    concurrency = {
        max_in_flight = 1,
        max_queued = 0
    }
})
cancellation_runtime:register_tool({
    name = "lookup",
    input_schema = { type = "object" },
    handler = function()
        return "looked up"
    end
})
cancellation_runtime:start()
local cancellation_agent = cancellation_runtime:create_aitheron({
    name = "cancel-tool-loop"
})
local cancellation_execution = assert(
    cancellation_runtime:submit_aitheron_chat_stream(
        cancellation_agent,
        { role = "user", content = "cancel during follow-up" },
        { total_timeout = 2 }
    )
)

local events
local observed_tool_events = {}
for _ = 1, 5 do
    events = cancellation_runtime:poll_executions()
    for _, event in ipairs(events.stream_events) do
        if event.event then
            observed_tool_events[#observed_tool_events + 1] = event.event.type
        end
    end
    if second_request_started then
        break
    end
end
assert(observed_tool_events[1] == "tool_call_started")
assert(observed_tool_events[2] == "tool_call_finished")
assert(second_request_started)
assert(cancellation_runtime:cancel_execution(cancellation_execution))
local cancellation_state
for _ = 1, 3 do
    events = cancellation_runtime:poll_executions()
    for _, event in ipairs(events.stream_events) do
        if event.type == "cancelled" then
            cancellation_state = event.type
        end
    end
    if #events.completions > 0 then
        break
    end
end
assert(cancellation_state == "cancelled")
assert(events.completions[1].state == "CANCELLED")
assert(second_request_closed)
assert(#cancellation_runtime.aitherons.aitherons[cancellation_agent].history == 0)
cancellation_runtime:destroy_aitheron(cancellation_agent)
cancellation_runtime:stop()

now_ms = 0
local timeout_provider_calls = 0
local timeout_provider = {
    supports_tools = true,
    supports_worker_transport = true,
    chat = function()
        error("Scheduled tool loops must use provider streaming")
    end,
    chat_stream = function()
        timeout_provider_calls = timeout_provider_calls + 1
        return completed_stream({
            model = "timeout-test",
            finish_reason = "tool_calls",
            message = {
                role = "assistant",
                content = "",
                tool_calls = {
                    { id = "timeout-call", name = "advance", arguments = {} }
                }
            }
        })
    end
}
local timeout_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1,
    total_timeout = 1,
    chat_provider = timeout_provider,
    tools = { allow = { "advance" } },
    concurrency = {
        max_in_flight = 1,
        max_queued = 0
    }
})
timeout_runtime:register_tool({
    name = "advance",
    input_schema = { type = "object" },
    timeout = 1000,
    handler = function(_, context)
        assert(context.timeout == 0.005)
        assert(context.deadline_ms == 5)
        now_ms = 5
        return "too late"
    end
})
timeout_runtime:start()
local timeout_agent = timeout_runtime:create_aitheron({
    name = "timeout-tool-loop"
})
local timeout_execution = assert(timeout_runtime:submit_aitheron_chat_stream(
    timeout_agent,
    { role = "user", content = "expire during tool" },
    { total_timeout = 0.005 }
))
local timeout_stream_events = {}
local timeout_completed = false
for _ = 1, 20 do
    events = timeout_runtime:poll_executions()
    for _, event in ipairs(events.stream_events) do
        timeout_stream_events[#timeout_stream_events + 1] = event
    end
    if #events.completions > 0 then
        timeout_completed = true
        break
    end
end
assert(timeout_completed, "timeout execution did not complete")
assert(timeout_stream_events[1].event.type == "tool_call_started")
assert(timeout_stream_events[2].event.type == "tool_call_finished")
assert(timeout_stream_events[#timeout_stream_events].type == "timed_out")
assert(events.completions[1].id == timeout_execution)
assert(events.completions[1].state == "TIMED_OUT")
assert(timeout_provider_calls == 1)
assert(#timeout_runtime.aitherons.aitherons[timeout_agent].history == 0)
timeout_runtime:destroy_aitheron(timeout_agent)
timeout_runtime:stop()

now_ms = 0
local success_provider_calls = 0
local success_provider = {
    supports_tools = true,
    supports_worker_transport = true,
    chat = function()
        error("Scheduled tool loops must use provider streaming")
    end,
    chat_stream = function()
        success_provider_calls = success_provider_calls + 1
        if success_provider_calls == 1 then
            return completed_stream({
                model = "async-success",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "success-call", name = "lookup", arguments = {} }
                    }
                }
            })
        end
        return completed_stream({
            model = "async-success",
            finish_reason = "stop",
            message = { role = "assistant", content = "completed after tool" }
        })
    end
}
local success_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1,
    total_timeout = 1,
    chat_provider = success_provider,
    tools = { allow = { "lookup" } },
    concurrency = {
        max_in_flight = 1,
        max_queued = 0
    }
})
success_runtime:register_tool({
    name = "lookup",
    input_schema = { type = "object" },
    handler = function()
        return "looked up"
    end
})
success_runtime:start()
local success_agent = success_runtime:create_aitheron({
    name = "successful-tool-loop"
})
local success_execution = assert(success_runtime:submit_aitheron_chat_stream(
    success_agent,
    { role = "user", content = "complete with a tool" },
    { total_timeout = 1 }
))
local success_events = {}
for _ = 1, 5 do
    events = success_runtime:poll_executions()
    for _, event in ipairs(events.stream_events) do
        if event.event then
            success_events[#success_events + 1] = event.event.type
        else
            success_events[#success_events + 1] = event.type
        end
    end
    if #events.completions > 0 then
        break
    end
end
assert(success_events[1] == "tool_call_started")
assert(success_events[2] == "tool_call_finished")
assert(success_events[3] == "completed")
assert(events.completions[1].id == success_execution)
assert(events.completions[1].state == "SUCCEEDED")
assert(#success_runtime.aitherons.aitherons[success_agent].history == 4)
success_runtime:destroy_aitheron(success_agent)
success_runtime:stop()

-- Scheduled streams park on host tool requests until the host delivers the
-- result; they must not fail with host_tool_result_required on the next poll.
local host_provider = {
    supports_tools = true,
    supports_worker_transport = true,
    chat = function()
        error("Scheduled tool loops must use provider streaming")
    end,
    chat_stream = function(_, messages, options)
        local last = messages[#messages]
        if last.role == "tool" then
            return completed_stream({
                model = "async-host",
                finish_reason = "stop",
                message = { role = "assistant", content = "after host tool" }
            })
        end
        if last.content == "hang" then
            local channel = options._aither_transport.open_tcp(
                "provider.test", 80, 1000, 1000, nil, 1024)
            channel:send("GET /pending HTTP/1.1\r\n\r\n")
            return {
                next = function()
                    channel:receive(1)
                    return { type = "delta", content = "unexpected" }
                end,
                close = function()
                    channel:close()
                end
            }
        end
        if last.content == "host" then
            return completed_stream({
                model = "async-host",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "host-call", name = "host_lookup", arguments = {} }
                    }
                }
            })
        end
        return completed_stream({
            model = "async-host",
            finish_reason = "stop",
            message = { role = "assistant", content = "plain" }
        })
    end
}
local function new_host_runtime(max_in_flight)
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        debug = false,
        timeout = 5,
        total_timeout = 5,
        chat_provider = host_provider,
        tools = {
            allow = { "host_lookup" },
            host = {
                { name = "host_lookup", input_schema = { type = "object" } }
            }
        },
        concurrency = {
            max_in_flight = max_in_flight,
            max_queued = 4
        }
    })
    runtime:start()
    return runtime
end

local host_runtime = new_host_runtime(1)
local host_agent = host_runtime:create_aitheron({ name = "host-park" })
local host_execution = assert(host_runtime:submit_aitheron_chat_stream(
    host_agent, { role = "user", content = "host" }))
events = host_runtime:poll_executions()
assert(#events.stream_events == 1)
assert(events.stream_events[1].event.type == "tool_call_requested")
assert(events.stream_events[1].event.id == "host-call")
assert(#events.completions == 0)
-- Parked: further polls neither fail nor complete the stream.
events = host_runtime:poll_executions()
assert(#events.stream_events == 0 and #events.completions == 0)
local mismatch_ok = pcall(function()
    host_runtime:submit_execution_tool_result(
        host_execution, "wrong-call", { ok = true, result = "x" })
end)
assert(not mismatch_ok)
assert(host_runtime:submit_execution_tool_result(
    host_execution, "host-call", { ok = true, result = "host result" }))
local host_done = false
for _ = 1, 5 do
    events = host_runtime:poll_executions()
    if #events.completions > 0 then
        host_done = true
        break
    end
end
assert(host_done and events.completions[1].state == "SUCCEEDED")
assert(#host_runtime.aitherons.aitherons[host_agent].history == 4)
host_runtime:destroy_aitheron(host_agent)
host_runtime:stop()

-- Cancelling a stream blocked on transport I/O emits exactly one terminal
-- stream event, even though the transport cancellation later resumes the
-- coroutine. The Aitheron must accept new work afterwards.
local hang_runtime = new_host_runtime(1)
local hang_agent = hang_runtime:create_aitheron({ name = "hang-cancel" })
local hang_execution = assert(hang_runtime:submit_aitheron_chat_stream(
    hang_agent, { role = "user", content = "hang" }))
hang_runtime:poll_executions()
assert(hang_runtime:cancel_execution(hang_execution))
local hang_terminals = 0
local hang_completions = 0
for _ = 1, 5 do
    events = hang_runtime:poll_executions()
    for _, stream_event in ipairs(events.stream_events) do
        if stream_event.id == hang_execution and stream_event.type then
            hang_terminals = hang_terminals + 1
            assert(stream_event.type == "cancelled")
        end
    end
    hang_completions = hang_completions + #events.completions
end
assert(hang_terminals == 1, "expected one terminal stream event")
assert(hang_completions == 1, "expected one completion")
local after_execution = assert(hang_runtime:submit_aitheron_chat_stream(
    hang_agent, { role = "user", content = "plain" }))
local after_done = false
for _ = 1, 5 do
    events = hang_runtime:poll_executions()
    if #events.completions > 0 then
        after_done = events.completions[1].id == after_execution
            and events.completions[1].state == "SUCCEEDED"
        break
    end
end
assert(after_done)
hang_runtime:destroy_aitheron(hang_agent)
hang_runtime:stop()

-- A chat cancelled while still queued never starts its task, but still
-- emits exactly one terminal stream event.
local queued_runtime = new_host_runtime(1)
local queued_agent_a = queued_runtime:create_aitheron({ name = "queued-a" })
local queued_agent_b = queued_runtime:create_aitheron({ name = "queued-b" })
local blocking_execution = assert(queued_runtime:submit_aitheron_chat_stream(
    queued_agent_a, { role = "user", content = "hang" }))
local queued_execution = assert(queued_runtime:submit_aitheron_chat_stream(
    queued_agent_b, { role = "user", content = "plain" }))
queued_runtime:poll_executions()
assert(queued_runtime:cancel_execution(queued_execution))
local queued_terminals = 0
local queued_completions = 0
for _ = 1, 5 do
    events = queued_runtime:poll_executions()
    for _, stream_event in ipairs(events.stream_events) do
        if stream_event.id == queued_execution and stream_event.type then
            queued_terminals = queued_terminals + 1
            assert(stream_event.type == "cancelled")
            assert(stream_event.aitheron_id == queued_agent_b)
        end
    end
    for _, completion in ipairs(events.completions) do
        if completion.id == queued_execution then
            queued_completions = queued_completions + 1
            assert(completion.state == "CANCELLED")
        end
    end
end
assert(queued_terminals == 1, "queued chat must emit one terminal stream event")
assert(queued_completions == 1)
assert(queued_runtime:cancel_execution(blocking_execution))
queued_runtime:poll_executions()
queued_runtime:stop({ mode = "cancel" })

print("Async tool loop tests passed")
