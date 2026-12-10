local now_ms = 0
local advance_after_dispatch = false
local pool = {
    closed = false,
    cancel = function()
        return true
    end,
    poll = function()
        return {}
    end,
    close = function(self)
        self.closed = true
    end
}

package.preload["aither.transport._native"] = function()
    return {
        monotonic_ms = function()
            return now_ms
        end,
        new_worker_pool = function()
            return pool
        end
    }
end

local Aither = require("aither")
local complete_after_deadline = true

local provider = {
    supports_worker_transport = true,
    chat = function()
        error("The synchronous chat path must not run")
    end,
    chat_stream = function()
        return {
            next = function()
                if complete_after_deadline then
                    now_ms = 1
                end
                return {
                    type = "completed",
                    response = {
                        message = {
                            role = "assistant",
                            content = "late response"
                        },
                        model = "deadline-test"
                    }
                }
            end,
            close = function() end
        }
    end
}

local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1,
    total_timeout = 1,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 1,
        max_queued = 0
    }
})
runtime:start()
local poll_scheduler = runtime.scheduler.poll
runtime.scheduler.poll = function(scheduler)
    local batch = poll_scheduler(scheduler)
    if advance_after_dispatch then
        now_ms = 1
        advance_after_dispatch = false
    end
    return batch
end
local aitheron_id = runtime:create_aitheron({ name = "deadline" })
local execution_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id,
    { role = "user", content = "expire before completion" },
    { total_timeout = 0.001 }
))

local events = runtime:poll_executions()
assert(#events.stream_events == 1)
assert(events.stream_events[1].id == execution_id)
assert(events.stream_events[1].aitheron_id == aitheron_id)
assert(events.stream_events[1].agent_id == nil)
assert(events.stream_events[1].type == "timed_out")
assert(events.stream_events[1].event == nil)
assert(#runtime.aitherons.aitherons[aitheron_id].history == 0)

assert(#events.completions == 1)
assert(events.completions[1].id == execution_id)
assert(events.completions[1].state == "TIMED_OUT")

now_ms = 0
complete_after_deadline = false
local startup_deadline_execution_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id,
    { role = "user", content = "expire before stream startup" },
    { total_timeout = 0.001 }
))
advance_after_dispatch = true
events = runtime:poll_executions()
assert(#events.stream_events == 1)
assert(events.stream_events[1].id == startup_deadline_execution_id)
assert(
    events.stream_events[1].type == "timed_out",
    "startup deadline event was " .. tostring(events.stream_events[1].type)
)
assert(events.stream_events[1].event == nil)
assert(#runtime.aitherons.aitherons[aitheron_id].history == 0)
assert(#events.completions == 1)
assert(events.completions[1].id == startup_deadline_execution_id)
assert(events.completions[1].state == "TIMED_OUT")

now_ms = 0
local successful_execution_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id,
    { role = "user", content = "complete before deadline" },
    { total_timeout = 0.001 }
))
events = runtime:poll_executions()
assert(#events.stream_events == 1)
assert(events.stream_events[1].id == successful_execution_id)
assert(events.stream_events[1].event.type == "completed")
assert(#runtime.aitherons.aitherons[aitheron_id].history == 2)
assert(#events.completions == 1)
assert(events.completions[1].id == successful_execution_id)
assert(events.completions[1].state == "SUCCEEDED")

runtime:stop()
assert(pool.closed)

-- An async tool submitted after an Aitheron chat must not swallow its start.
now_ms = 0
local interleaved = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 1,
    total_timeout = 1,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 2,
        max_queued = 0
    }
})
interleaved:start()
local actor_id = interleaved:create_aitheron({ name = "interleaved" })
local chat_id = assert(interleaved:submit_aitheron_chat_stream(
    actor_id,
    { role = "user", content = "chat next to an async tool" }
))
assert(interleaved:submit_async_tool({ name = "x" }))
events = interleaved:poll_executions()
assert(#events.stream_events == 1)
assert(events.stream_events[1].id == chat_id)
assert(events.stream_events[1].event.type == "completed")
assert(#events.completions == 1)
assert(events.completions[1].id == chat_id)
interleaved:stop({ mode = "cancel" })

print("runtime async deadline tests passed")
