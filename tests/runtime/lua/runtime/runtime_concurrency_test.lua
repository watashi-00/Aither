local fake_clock = 0
package.preload["aither.transport._native"] = function()
    return {
        monotonic_ms = function()
            fake_clock = fake_clock + 1
            return fake_clock
        end
    }
end

local Aither = require("aither")
local NativeTransport = require("aither.transport.native")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local function new_runtime()
    return Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        debug = false,
        timeout = 3,
        chat_provider = {
            chat = function()
                return {
                    message = { role = "assistant", content = "done" },
                    model = "fake"
                }
            end
        },
        concurrency = {
            max_in_flight = 1,
            max_queued = 1,
            provider_limits = { fake = 1 }
        }
    })
end

local runtime = new_runtime()
local narrower_worker_pool = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function()
            return {
                message = { role = "assistant", content = "done" },
                model = "fake"
            }
        end
    },
    concurrency = {
        max_in_flight = 4,
        max_queued = 0,
        worker_count = 2
    }
})
assert(narrower_worker_pool.config.concurrency.max_in_flight == 4)
assert(narrower_worker_pool.config.concurrency.worker_count == 2)

runtime:start()
local agent_id = runtime:create_aitheron({ name = "scheduled" })
local deadline_ms = NativeTransport.monotonic_ms() + 60000
assert_error(function()
    runtime:submit_execution({ payload = "bad agent" }, "fake", deadline_ms, 1.5)
end, "aitheron_id")
local execution_id = assert(runtime:submit_execution(
    { payload = "request" },
    "fake",
    deadline_ms,
    agent_id
))
local events = runtime:poll_executions()
assert(#events.requests == 1)
assert(events.requests[1].id == execution_id)
assert(events.requests[1].aitheron_id == agent_id)
assert(events.requests[1].agent_id == nil)
assert(events.requests[1].request.payload == "request")

assert_error(function()
    runtime:aitheron_chat(agent_id, { role = "user", content = "racing turn" })
end, "active scheduled execution")
assert_error(function() runtime:clear_aitheron_history(agent_id) end, "active scheduled execution")
assert_error(function() runtime:destroy_aitheron(agent_id) end, "active scheduled execution")
assert_error(function() runtime:stop() end, "scheduled executions")

runtime:complete_execution(execution_id, { answer = "done" })
events = runtime:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].id == execution_id)
assert(events.completions[1].aitheron_id == agent_id)
assert(events.completions[1].agent_id == nil)
assert(events.completions[1].state == "SUCCEEDED")
assert(events.completions[1].result.answer == "done")

local cancelled_id = assert(runtime:submit_execution(
    { payload = "cancel me" },
    "fake",
    NativeTransport.monotonic_ms() + 60000,
    agent_id
))
events = runtime:poll_executions()
assert(#events.requests == 1 and events.requests[1].id == cancelled_id)
assert(runtime:cancel_execution(cancelled_id))
events = runtime:poll_executions()
assert(#events.cancellations == 1)
assert(events.cancellations[1].id == cancelled_id)
assert(events.cancellations[1].aitheron_id == agent_id)
assert(events.cancellations[1].agent_id == nil)
runtime:acknowledge_execution_cancel(cancelled_id)
events = runtime:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].state == "CANCELLED")
runtime:stop()

local unconfigured_runtime = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1
})
unconfigured_runtime:start()
assert_error(function()
    unconfigured_runtime:poll_executions()
end, "concurrency is not configured")
unconfigured_runtime:stop()

assert_error(function()
    Aither.new({
        max_resident_aitherons = 1,
        debug = false,
        timeout = 1,
        concurrency = { max_in_flight = 0, max_queued = 0 }
    })
end, "concurrency.max_in_flight")

assert_error(function()
    Aither.new({
        max_resident_aitherons = 1,
        debug = false,
        timeout = 1,
        concurrency = {
            max_in_flight = 2,
            max_queued = 0,
            worker_count = 3
        }
    })
end, "worker_count")

print("runtime concurrency tests passed")
