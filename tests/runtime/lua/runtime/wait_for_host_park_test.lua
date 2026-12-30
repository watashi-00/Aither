-- Host-projected wait must not park on the worker pool while a task is
-- ready or a consumed poll batch carried stream events. Poll resumes
-- tasks that were ready before worker events, but a task resumed by a
-- worker event yields its delta and becomes ready for the next poll.
-- The wait loop drains that ready work instead of waiting for another
-- native event that may never arrive (the tail defect in PR #385).

local now_ms = 100000
local pools = {}
local wait_calls = 0

local function new_pool()
    local pool = {
        next_id = 0,
        pending = {},
        queued_events = {},
        closed = false
    }
    function pool:submit(_, _, _)
        self.next_id = self.next_id + 1
        self.pending[self.next_id] = true
        return self.next_id
    end
    function pool:cancel(id)
        self.pending[id] = nil
        self.queued_events[#self.queued_events + 1] = {
            id = id,
            type = "cancelled"
        }
        return true
    end
    function pool:poll()
        local events = self.queued_events
        self.queued_events = {}
        return events
    end
    function pool:deliver(id, event_type, data)
        if not self.pending[id] then
            return false
        end
        self.pending[id] = nil
        self.queued_events[#self.queued_events + 1] = {
            id = id,
            type = event_type,
            data = data,
            error = event_type == "failed" and "boom" or nil
        }
        return true
    end
    function pool:wait(milliseconds)
        wait_calls = wait_calls + 1
        now_ms = now_ms + milliseconds
        return 0
    end
    function pool:stats()
        return {
            workers_busy = 0,
            pool_queued = 0,
            queue_wait_ms = { average = 0, maximum = 0, samples = 0 }
        }
    end
    function pool:close()
        self.closed = true
    end
    pools[#pools + 1] = pool
    return pool
end

package.preload["aither.transport._native"] = function()
    return {
        monotonic_ms = function()
            return now_ms
        end,
        sleep_ms = function(milliseconds)
            now_ms = now_ms + milliseconds
        end,
        new_worker_pool = function()
            return new_pool()
        end
    }
end

local Aither = require("aither")

local provider = {
    supports_worker_transport = true,
    chat = function()
        error("The synchronous chat path must not run")
    end,
    chat_stream = function(_, _, options)
        local channel = options._aither_transport.open_tcp(
            "provider.test", 80, 60000, 60000, nil, 1024)
        channel:send("park-probe")
        local received = false
        return {
            next = function()
                if not received then
                    received = true
                    channel:receive(64)
                    return { type = "delta", content = "x" }
                end
                return {
                    type = "completed",
                    response = {
                        model = "fake",
                        finish_reason = "stop",
                        message = { role = "assistant", content = "x" }
                    }
                }
            end,
            close = function()
                channel:close()
            end
        }
    end
}

local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    timeout = 5,
    total_timeout = 10,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 1,
        max_queued = 1,
        worker_count = 1
    }
})
runtime:start()
local aitheron_id = runtime:create_aitheron({ name = "park-probe" })
local execution_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id, { role = "user", content = "hi" }, {}))

local events = runtime:poll_executions()
assert(#events.completions == 0)
local pool = pools[1]
assert(pool.pending[1] == true)

-- No data yet: with no ready task the wait may park once and return
-- empty when its slice timeout expires.
local result = runtime:wait_executions_for_host(10)
assert(#result.completions == 0)
assert(wait_calls == 1,
    "wait without ready work should park once, parked " .. wait_calls)

-- Deliver the transport data. The poll inside the wait resumes the task,
-- which yields a delta and becomes ready. Projection discards the delta,
-- so the wait must not park while that ready task is pending; it must
-- loop and resume it to completion without another worker-pool wait.
assert(pool:deliver(1, "data", "payload"))
result = runtime:wait_executions_for_host(10)
assert(#result.completions == 1)
assert(result.completions[1].id == execution_id)
assert(result.completions[1].state == "SUCCEEDED")
assert(wait_calls == 1,
    "wait parked while a ready task was pending, parked " .. wait_calls)

-- The same rule covers a task that completes immediately after a worker
-- event without any park at all.
local second_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id, { role = "user", content = "hi again" }, {}))
assert(runtime:poll_executions().completions[1] == nil)
-- The previous completed task holds the stream until commit; the new
-- execution starts on the next poll and yields to the worker pool.
assert(pool.pending[2] == true)
local waits_before = wait_calls
assert(pool:deliver(2, "data", "payload"))
result = runtime:wait_executions_for_host(10)
assert(#result.completions == 1)
assert(result.completions[1].id == second_id)
assert(wait_calls == waits_before,
    "immediate completion after worker data must not park, parked "
        .. (wait_calls - waits_before))

runtime:stop()
assert(pool.closed)
print("wait_for_host park tests passed")
