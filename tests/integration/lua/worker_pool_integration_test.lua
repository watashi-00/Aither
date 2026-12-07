local Aither = require("aither")
local OllamaChat = require("aither.providers.ollama_chat")
local NativeTransport = require("aither.transport.native")

local port = assert(tonumber(os.getenv("AITHER_TEST_HTTP_PORT")))
local provider = OllamaChat.new({
    model = "fake-model",
    base_url = "http://127.0.0.1:" .. port
})
local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 3,
    debug = false,
    timeout = 1,
    total_timeout = 4,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 2,
        max_queued = 2,
        max_pending_events = 4,
        worker_count = 2
    }
})

runtime:start()
local first_agent = runtime:create_aitheron({ name = "first" })
local second_agent = runtime:create_aitheron({ name = "second" })
local third_agent = runtime:create_aitheron({ name = "third" })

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

local function wait_for(ids, expected_state, timeout_ms)
    local results = { completions = {} }
    local started = NativeTransport.monotonic_ms()
    while NativeTransport.monotonic_ms() - started < timeout_ms do
        collect_events(runtime:poll_executions(), results)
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

runtime:stop()
print("native worker pool integration tests passed")
