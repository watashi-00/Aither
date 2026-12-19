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
runtime:stop({ mode = "cancel" })
assert(runtime:status() == "STOPPED", "runtime should be STOPPED after cancel stop")

-- Create a new runtime for the remainder of the test since stop() is terminal.
local runtime2 = Aither.new({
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
        max_in_flight = 4,
        max_queued = 4,
        max_pending_events = 65536,
        provider_limits = {}
    }
})
runtime2.scheduler.clock = NativeTransport.monotonic_ms
runtime2:start()

local agent_id2 = runtime2:create_aitheron({ name = "scheduled2" })
local execution_id2 = assert(runtime2:submit_execution(
    { payload = "request" },
    "fake",
    NativeTransport.monotonic_ms() + 60000,
    agent_id2
))
events = runtime2:poll_executions()
assert(#events.requests == 1)
assert(events.requests[1].id == execution_id2)
assert(events.requests[1].request.payload == "request")

assert_error(function()
    runtime2:aitheron_chat(agent_id2, { role = "user", content = "racing turn" })
end, "active scheduled execution")
assert_error(function() runtime2:clear_aitheron_history(agent_id2) end, "active scheduled execution")
assert_error(function() runtime2:destroy_aitheron(agent_id2) end, "active scheduled execution")

runtime2:complete_execution(execution_id2, { answer = "done" })
events = runtime2:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].id == execution_id2)
assert(events.completions[1].aitheron_id == agent_id2)
assert(events.completions[1].agent_id == nil)
assert(events.completions[1].state == "SUCCEEDED")
assert(events.completions[1].result.answer == "done")

local cancelled_id = assert(runtime2:submit_execution(
    { payload = "cancel me" },
    "fake",
    NativeTransport.monotonic_ms() + 60000,
    agent_id2
))
events = runtime2:poll_executions()
assert(#events.requests == 1 and events.requests[1].id == cancelled_id)

-- Cancel mode should cancel the in-flight execution.
runtime2:cancel_execution(cancelled_id)

runtime2:stop({ mode = "cancel" })
assert(runtime2:status() == "STOPPED", "runtime should be STOPPED")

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

-- The worker cap is 256 (issue #105): 256 is accepted when
-- max_in_flight allows it, 257 is rejected even then. The pool itself
-- is created lazily, so constructing these Runtimes spawns no threads.
local max_workers_runtime = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1,
    concurrency = {
        max_in_flight = 256,
        max_queued = 0,
        worker_count = 256
    }
})
assert(max_workers_runtime.config.concurrency.worker_count == 256)
assert_error(function()
    Aither.new({
        max_resident_aitherons = 1,
        debug = false,
        timeout = 1,
        concurrency = {
            max_in_flight = 512,
            max_queued = 0,
            worker_count = 257
        }
    })
end, "worker_count")

print("runtime concurrency tests passed")
