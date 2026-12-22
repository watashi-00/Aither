local Aither = require("aither")
local OllamaChat = require("aither.providers.ollama.chat")
local NativeTransport = require("aither.transport.native")

local port = assert(tonumber(os.getenv("AITHER_TEST_HTTP_PORT")))
local provider = OllamaChat.new({
    model = "fake-model",
    base_url = "http://127.0.0.1:" .. port
})
local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 24,
    timeout = 5,
    total_timeout = 30,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 20,
        max_queued = 0,
        max_pending_events = 128,
        worker_count = 4
    }
})

runtime:start()
local first_agent = runtime:create_aitheron({ name = "first" })
local second_agent = runtime:create_aitheron({ name = "second" })
local third_agent = runtime:create_aitheron({ name = "third" })
local initial_diagnostics = runtime:concurrency_diagnostics()
assert(initial_diagnostics.workers_busy == 0)
assert(initial_diagnostics.pool_queued == 0)

local function collect_events(events, results)
    for _, item in ipairs(events.stream_events) do
        if item.event and item.event.type == "delta" then
            results[item.id] = (results[item.id] or "") .. item.event.content
        elseif item.type == "failed" then
            error("asynchronous stream failed: " .. tostring(item.error))
        end
    end
    for _, item in ipairs(events.completions) do
        results.completions[item.id] = item.state
        if item.state == "FAILED" then
            error("execution failed: " .. tostring(item.error))
        end
    end
end

local function wait_for(ids, expected_state, timeout_ms, target_runtime)
    local results = { completions = {} }
    local started = NativeTransport.monotonic_ms()
    while NativeTransport.monotonic_ms() - started < timeout_ms do
        local execution_runtime = target_runtime or runtime
        collect_events(execution_runtime:poll_executions(), results)
        local complete = true
        for _, id in ipairs(ids) do
            if results.completions[id] ~= expected_state then
                complete = false
                break
            end
        end
        if complete then
            return results
        end
    end
    error("timed out waiting for Runtime execution events")
end

local function wait_for_pool_queued(target_runtime, expected, timeout_ms)
    local deadline = NativeTransport.monotonic_ms() + timeout_ms
    while true do
        target_runtime:poll_executions()
        local stats = target_runtime:concurrency_diagnostics()
        if stats.pool_queued == expected
            or NativeTransport.monotonic_ms() >= deadline then
            return stats
        end
    end
end

local first_id = assert(runtime:submit_aitheron_chat_stream(first_agent, {
    role = "user",
    content = "concurrent-first"
}))
local second_id = assert(runtime:submit_aitheron_chat_stream(second_agent, {
    role = "user",
    content = "concurrent-second"
}))
local initial = wait_for({ first_id, second_id }, "SUCCEEDED", 3000)
assert(initial[first_id] == "hello world")
assert(initial[second_id] == "hello world")

local history_id = assert(runtime:submit_aitheron_chat_stream(first_agent, {
    role = "user",
    content = "history-check"
}))
wait_for({ history_id }, "SUCCEEDED", 3000)

local large_id = assert(runtime:submit_aitheron_chat_stream(second_agent, {
    role = "user",
    content = "large-stream"
}))
runtime:poll_executions()
local pause_started = NativeTransport.monotonic_ms()
while NativeTransport.monotonic_ms() - pause_started < 100 do
end
local large = wait_for({ large_id }, "SUCCEEDED", 3000)
assert(large[large_id] == string.rep("x", 512), "stream data was lost under backpressure")

local cancel_id = assert(runtime:submit_aitheron_chat_stream(third_agent, {
    role = "user",
    content = "cancel-this"
}))
runtime:poll_executions()
assert(runtime:cancel_execution(cancel_id))
local cancelled = wait_for({ cancel_id }, "CANCELLED", 2000)
assert(cancelled.completions[cancel_id] == "CANCELLED")

local failure_id = assert(runtime:submit_aitheron_chat_stream(third_agent, {
    role = "user",
    content = "fail-request"
}))
local failed = { completions = {} }
local failure_started = NativeTransport.monotonic_ms()
while NativeTransport.monotonic_ms() - failure_started < 3000 do
    local events = runtime:poll_executions()
    for _, item in ipairs(events.stream_events) do
        if item.type == "failed" then
            failed.error = item.error
        end
    end
    for _, item in ipairs(events.completions) do
        failed.completions[item.id] = item.state
    end
    if failed.completions[failure_id] then
        break
    end
end
assert(failed.completions[failure_id] == "FAILED")
assert(failed.error and failed.error:find("HTTP 500", 1, true))

local timeout_id = assert(runtime:submit_aitheron_chat_stream(third_agent, {
    role = "user",
    content = "timeout-this"
}, { timeout = 1, total_timeout = 0.1 }))
local timed_out = wait_for({ timeout_id }, "TIMED_OUT", 2000)
assert(timed_out.completions[timeout_id] == "TIMED_OUT")

local batch_agents = {}
local batch_ids = {}
-- Drain the native pool before the batch to ensure enough slots.
-- Requests from earlier tests may still be in flight.
local drain_deadline = NativeTransport.monotonic_ms() + 10000
while NativeTransport.monotonic_ms() < drain_deadline do
    runtime:poll_executions()
    local drain_stats = runtime:concurrency_diagnostics()
    if drain_stats.workers_busy == 0 then
        break
    end
end
assert(runtime:concurrency_diagnostics().workers_busy == 0,
    "native pool should be idle before batch submission")
for index = 1, 20 do
    batch_agents[index] = runtime:create_aitheron({ name = "pool-batch-" .. index })
    batch_ids[index] = assert(runtime:submit_aitheron_chat_stream(
        batch_agents[index],
        { role = "user", content = "pool-batch-" .. index },
        { timeout = 5, total_timeout = 30 }
    ))
end

local batch_started = NativeTransport.monotonic_ms()
local batch_results = { completions = {} }
local batch_stats
local stats_deadline = batch_started + 2000
while NativeTransport.monotonic_ms() < stats_deadline do
    collect_events(runtime:poll_executions(), batch_results)
    batch_stats = runtime:concurrency_diagnostics()
    if batch_stats.workers_busy == 4 and batch_stats.pool_queued == 16 then
        break
    end
end
assert(batch_stats.workers_busy == 4, "expected all four native workers to be busy")
assert(batch_stats.pool_queued == 16, "expected sixteen requests queued in the native pool")

local batch = wait_for(batch_ids, "SUCCEEDED", 25000)
for _, id in ipairs(batch_ids) do
    assert(batch[id] == "hello world")
end
local batch_duration_ms = NativeTransport.monotonic_ms() - batch_started
assert(
    batch_duration_ms >= 12000 and batch_duration_ms <= 22000,
    "20 requests on four workers should take about five three-second batches; got "
        .. tostring(batch_duration_ms) .. "ms"
)
local completed_stats = runtime:concurrency_diagnostics()
assert(completed_stats.queue_wait_ms.samples >= 16)
assert(completed_stats.queue_wait_ms.average > 0)
assert(completed_stats.queue_wait_ms.maximum >= completed_stats.queue_wait_ms.average)

local queued_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 3,
    timeout = 5,
    total_timeout = 5,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 2,
        max_queued = 0,
        max_pending_events = 8,
        worker_count = 1
    }
})
queued_runtime:start()
local blocker_agent = queued_runtime:create_aitheron({ name = "queued-blocker" })
local timeout_agent = queued_runtime:create_aitheron({ name = "queued-timeout" })
local cancel_agent = queued_runtime:create_aitheron({ name = "queued-cancel" })
-- The blocker deadline must comfortably exceed its 2.5s server delay
-- plus the queued timeout/cancel sequence on a loaded CI runner; agent
-- tasks in WAITING_IO now complete directly at their deadline.
local blocker_id = assert(queued_runtime:submit_aitheron_chat_stream(
    blocker_agent,
    { role = "user", content = "queued-blocker" },
    { timeout = 30, total_timeout = 30 }
))
local queue_deadline = NativeTransport.monotonic_ms() + 1000
while NativeTransport.monotonic_ms() < queue_deadline do
    queued_runtime:poll_executions()
    local stats = queued_runtime:concurrency_diagnostics()
    if stats.workers_busy == 1 then
        break
    end
end
assert(queued_runtime:concurrency_diagnostics().workers_busy == 1)

local queued_timeout_id = assert(queued_runtime:submit_aitheron_chat_stream(
    timeout_agent,
    { role = "user", content = "queued-timeout" },
    { timeout = 5, total_timeout = 0.1 }
))
-- Dispatch to the native pool happens while polling, so wait for the
-- queued state instead of asserting it after a single poll. The wait
-- stays inside the 100ms total deadline of the queued request.
local queued_timeout_stats = wait_for_pool_queued(queued_runtime, 1, 80)
assert(queued_timeout_stats.pool_queued == 1,
    "expected the timed request to queue in the native pool, got pool_queued="
        .. queued_timeout_stats.pool_queued
        .. " workers_busy=" .. queued_timeout_stats.workers_busy)
local timeout_result = wait_for(
    { queued_timeout_id },
    "TIMED_OUT",
    1000,
    queued_runtime
)
assert(timeout_result.completions[queued_timeout_id] == "TIMED_OUT")

local queued_cancel_id = assert(queued_runtime:submit_aitheron_chat_stream(
    cancel_agent,
    { role = "user", content = "queued-cancel" },
    { timeout = 5, total_timeout = 5 }
))
local queued_cancel_stats = wait_for_pool_queued(queued_runtime, 1, 1000)
assert(queued_cancel_stats.pool_queued == 1,
    "expected the cancelled request to queue in the native pool, got pool_queued="
        .. queued_cancel_stats.pool_queued
        .. " workers_busy=" .. queued_cancel_stats.workers_busy)
local cancel_started = NativeTransport.monotonic_ms()
assert(queued_runtime:cancel_execution(queued_cancel_id))
local cancel_result = wait_for(
    { queued_cancel_id },
    "CANCELLED",
    100,
    queued_runtime
)
assert(cancel_result.completions[queued_cancel_id] == "CANCELLED")
assert(
    NativeTransport.monotonic_ms() - cancel_started < 100,
    "cancelling a queued request should complete in under 100ms"
)

local blocker_result = wait_for(
    { blocker_id },
    "SUCCEEDED",
    5000,
    queued_runtime
)
assert(blocker_result[blocker_id] == "hello world")
-- Driving a stream with wait_executions parks the owner thread between
-- native pool events instead of busy-polling poll_executions.
local waited_id = assert(queued_runtime:submit_aitheron_chat_stream(
    blocker_agent,
    { role = "user", content = "concurrent-first" }
))
local waited = { completions = {} }
local wait_iterations = 0
local wait_deadline = NativeTransport.monotonic_ms() + 5000
while waited.completions[waited_id] == nil
    and NativeTransport.monotonic_ms() < wait_deadline do
    collect_events(queued_runtime:wait_executions(1000), waited)
    wait_iterations = wait_iterations + 1
end
assert(waited.completions[waited_id] == "SUCCEEDED")
assert(waited[waited_id] == "hello world")
assert(wait_iterations < 100,
    "wait_executions should park between events, iterated "
        .. wait_iterations .. " times")

queued_runtime:stop()

runtime:stop()
print("native worker pool integration tests passed")
