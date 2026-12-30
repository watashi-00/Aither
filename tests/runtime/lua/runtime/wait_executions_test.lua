local Aither = require("aither")
local NativeTransport = require("aither.transport.native")

local function new_runtime(max_in_flight, max_queued)
    local runtime = Aither.new({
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
            max_in_flight = max_in_flight,
            max_queued = max_queued
        }
    })
    runtime:start()
    return runtime
end

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

-- os.clock is process CPU time on POSIX but wall time on Windows, so the
-- idle-CPU assertions only apply off Windows; the elapsed-time assertions
-- prove parking on both. Native pool tests measure CPU on Windows too.
local cpu_clock_is_cpu_time = package.config:sub(1, 1) ~= "\\"

local function assert_idle_cpu(cpu_elapsed)
    if cpu_clock_is_cpu_time then
        assert(cpu_elapsed < 0.1,
            "parked wait should not burn CPU, used " .. cpu_elapsed .. " s")
    end
end

local function assert_empty(events)
    assert(#events.requests == 0)
    assert(#events.cancellations == 0)
    assert(#events.completions == 0)
    assert(#events.stream_events == 0)
end

local runtime = new_runtime(2, 2)

-- Idle waits return immediately instead of parking.
local started = NativeTransport.monotonic_ms()
assert_empty(runtime:wait_executions(5000))
assert_empty(runtime:wait_executions())
assert(NativeTransport.monotonic_ms() - started < 1000,
    "idle wait_executions should return immediately")

assert_error(function() runtime:wait_executions(-1) end, "timeout_ms")
assert_error(function() runtime:wait_executions(1.5) end, "timeout_ms")

-- A wait with a bounded timeout parks without burning CPU and returns
-- empty when the timeout expires before any event or deadline.
local long_id = assert(runtime:submit_execution(
    { payload = "long" }, "fake", NativeTransport.monotonic_ms() + 10000))
local events = runtime:poll_executions()
assert(#events.requests == 1 and events.requests[1].id == long_id)
started = NativeTransport.monotonic_ms()
local cpu_started = os.clock()
assert_empty(runtime:wait_executions(300))
local elapsed = NativeTransport.monotonic_ms() - started
local cpu_elapsed = os.clock() - cpu_started
assert(elapsed >= 250 and elapsed < 3000,
    "wait should park until its timeout, took " .. elapsed .. " ms")
assert_idle_cpu(cpu_elapsed)

-- Cancellation already pending is returned without parking.
assert(runtime:cancel_execution(long_id))
started = NativeTransport.monotonic_ms()
events = runtime:wait_executions(5000)
assert(NativeTransport.monotonic_ms() - started < 1000,
    "pending cancellation should wake the wait immediately")
assert(#events.cancellations == 1)
assert(events.cancellations[1].id == long_id)
assert(events.cancellations[1].reason == "CANCELLED")
runtime:acknowledge_execution_cancel(long_id)
events = runtime:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].state == "CANCELLED")

-- The total deadline is enforced while parked: the wait wakes at the
-- deadline with the timeout cancellation, not at its own timeout.
local deadline_id = assert(runtime:submit_execution(
    { payload = "deadline" }, "fake", NativeTransport.monotonic_ms() + 400))
events = runtime:poll_executions()
assert(#events.requests == 1 and events.requests[1].id == deadline_id)
started = NativeTransport.monotonic_ms()
cpu_started = os.clock()
events = runtime:wait_executions(10000)
elapsed = NativeTransport.monotonic_ms() - started
cpu_elapsed = os.clock() - cpu_started
assert(elapsed >= 300 and elapsed < 3000,
    "wait should wake at the execution deadline, took " .. elapsed .. " ms")
assert_idle_cpu(cpu_elapsed)
assert(#events.cancellations == 1)
assert(events.cancellations[1].id == deadline_id)
assert(events.cancellations[1].reason == "TIMED_OUT")
runtime:acknowledge_execution_cancel(deadline_id)
events = runtime:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].state == "TIMED_OUT")
assert_empty(runtime:poll_executions())

runtime:stop({ mode = "cancel" })

-- A queued execution reaching its deadline wakes the wait with its
-- terminal completion while the in-flight execution keeps running.
local queued_runtime = new_runtime(1, 1)
local blocker_id = assert(queued_runtime:submit_execution(
    { payload = "blocker" }, "fake", NativeTransport.monotonic_ms() + 10000))
events = queued_runtime:poll_executions()
assert(#events.requests == 1 and events.requests[1].id == blocker_id)
local queued_id = assert(queued_runtime:submit_execution(
    { payload = "queued" }, "fake", NativeTransport.monotonic_ms() + 300))
started = NativeTransport.monotonic_ms()
events = queued_runtime:wait_executions(10000)
elapsed = NativeTransport.monotonic_ms() - started
assert(elapsed >= 200 and elapsed < 3000,
    "wait should wake at the queued deadline, took " .. elapsed .. " ms")
assert(#events.completions == 1)
assert(events.completions[1].id == queued_id)
assert(events.completions[1].state == "TIMED_OUT")
queued_runtime:stop({ mode = "cancel" })

-- Host projection: wait_executions_for_host returns only projected
-- completions, omitting empty requests/cancellations/stream_events and
-- the unread completion aitheron_id/provider fields, while
-- wait_executions keeps the full four-array shape for direct Lua
-- consumers.
do
    local host_runtime = new_runtime(2, 2)
    local function count_keys(value)
        local total = 0
        for key, item in pairs(value) do
            if type(key) == "string" then
                total = total + 1
            end
            if type(item) == "table" then
                total = total + count_keys(item)
            end
        end
        return total
    end
    local response = {
        id = "resp-1",
        aitheron_id = 7,
        model = "fake",
        message = { role = "assistant", content = "done" },
        finish_reason = "stop",
        usage = {
            prompt_tokens = 1,
            completion_tokens = 2,
            total_tokens = 3
        }
    }
    local projected_id = assert(host_runtime:submit_execution(
        { payload = "projected" }, "fake",
        NativeTransport.monotonic_ms() + 10000))
    events = host_runtime:poll_executions()
    assert(#events.requests == 1 and events.requests[1].id == projected_id)
    host_runtime:complete_execution(projected_id, response)
    local projected = host_runtime:wait_executions_for_host(1000)
    assert(projected.requests == nil, "empty requests must be omitted")
    assert(projected.cancellations == nil,
        "empty cancellations must be omitted")
    assert(projected.stream_events == nil,
        "empty stream_events must be omitted")
    assert(#projected.completions == 1)
    local completion = projected.completions[1]
    assert(completion.id == projected_id)
    assert(completion.state == "SUCCEEDED")
    assert(completion.aitheron_id == nil, "aitheron_id must be projected out")
    assert(completion.provider == nil, "provider must be projected out")
    assert(completion.result.message == response.message)
    assert(completion.result.model == "fake")
    assert(completion.result.id == nil, "response id must be projected out")
    assert(completion.result.aitheron_id == nil,
        "response aitheron_id must be projected out")
    -- completions + id/state/result + projected response fields.
    assert(count_keys(projected) == 13,
        "projected wait should cross 13 keys, got " .. count_keys(projected))

    -- The public wait shape is unchanged: four arrays, full completion.
    local full_id = assert(host_runtime:submit_execution(
        { payload = "full" }, "fake",
        NativeTransport.monotonic_ms() + 10000))
    events = host_runtime:poll_executions()
    assert(#events.requests == 1 and events.requests[1].id == full_id)
    host_runtime:complete_execution(full_id, response)
    local full = host_runtime:wait_executions(1000)
    assert(type(full.requests) == "table" and #full.requests == 0)
    assert(type(full.cancellations) == "table" and #full.cancellations == 0)
    assert(type(full.stream_events) == "table" and #full.stream_events == 0)
    assert(#full.completions == 1)
    assert(full.completions[1].provider == "fake",
        "wait_executions completion keeps provider")
    assert(full.completions[1].result == response)

    -- An idle host wait returns immediately with only completions.
    started = NativeTransport.monotonic_ms()
    local idle = host_runtime:wait_executions_for_host(5000)
    assert(NativeTransport.monotonic_ms() - started < 1000,
        "idle host wait should return immediately")
    assert(#idle.completions == 0 and idle.requests == nil)

    assert_error(function() host_runtime:wait_executions_for_host(-1) end,
        "timeout_ms")
    host_runtime:stop({ mode = "cancel" })
end

print("wait_executions tests passed")
