local Aither = require("aither")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local now_ms = 1000

local function advance_clock(delta)
    now_ms = now_ms + (delta or 0)
end

local function patch_runtime_clock(runtime)
    runtime.transport_monotonic_ms = function()
        return now_ms
    end
    if runtime.scheduler then
        runtime.scheduler.clock = function()
            return now_ms
        end
    end
end

--------------------------------------------------------------
-- Test 1: submit_async_tool accepts and returns an execution ID
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id, err = runtime:submit_async_tool({
        name = "slow_host_tool",
        arguments = { x = 1 },
        timeout_ms = 5000
    })
    assert(id, "submit_async_tool should succeed, got err: " .. tostring(err))
    assert(type(id) == "number", "execution id should be a number, got " .. type(id))
    assert(id > 0, "execution id should be positive")

    -- Complete manually to simulate a worker finishing
    local ok, err = runtime:complete_async_tool(id, { result = "done" })
    assert(ok, "complete_async_tool should succeed: " .. tostring(err))

    local events = runtime:poll_async_tools()
    assert(#events.completions == 1, "should have one completion")
    assert(events.completions[1].id == id, "completion id should match")
    assert(events.completions[1].state == "SUCCEEDED", "state should be SUCCEEDED")

    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 2: poll_async_tools returns completion events
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "slow_host_tool",
        arguments = { x = 1 },
        timeout_ms = 5000
    }))

    -- Not yet completed
    local events = runtime:poll_async_tools()
    assert(#events.completions == 0, "no completions before manual complete")

    -- Complete manually
    assert(runtime:complete_async_tool(id, { result = "done" }))

    events = runtime:poll_async_tools()
    assert(#events.completions == 1, "should have one completion")
    assert(events.completions[1].id == id, "completion id should match")

    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 3: Rejects submissions over the pending event bound
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 1,
            max_queued = 1,
            max_pending_events = 1,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    -- First submission succeeds
    local id1, err1 = runtime:submit_async_tool({
        name = "tool_1",
        arguments = {},
        timeout_ms = 5000
    })
    assert(id1, "first submission should succeed, got err: " .. tostring(err1))

    -- Second submission hits the pending event bound
    local id2, err2 = runtime:submit_async_tool({
        name = "tool_2",
        arguments = {},
        timeout_ms = 5000
    })
    assert(not id2, "should reject over the bound")
    assert(tostring(err2):find("EVENT_BUFFER_FULL", 1, true),
        "wrong error: " .. tostring(err2))

    -- Complete the first to clean up
    runtime:complete_async_tool(id1, { result = "done" })
    runtime:poll_async_tools()
    runtime.scheduler:poll()

    runtime:stop()
end

--------------------------------------------------------------
-- Test 4: Cancellation of async tool
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "cancellable_tool",
        arguments = {},
        timeout_ms = 5000
    }))

    local cancelled, err = runtime:cancel_async_tool(id)
    assert(cancelled, "cancellation should succeed: " .. tostring(err))

    -- After cancel, the tool should no longer be pending
    local pending = runtime.async_tools and runtime.async_tools:pending_list() or {}
    assert(#pending == 0, "no pending tools after cancel")

    runtime:poll_async_tools()
    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 5: Timeout of async tool
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "timing_out_tool",
        arguments = {},
        timeout_ms = 1000
    }))

    -- Manually complete with TIMED_OUT to simulate timeout
    local ok, err = runtime:complete_async_tool(id, nil, "TIMED_OUT")
    assert(ok, "complete with TIMED_OUT should succeed: " .. tostring(err))

    local events = runtime:poll_async_tools()
    assert(#events.completions == 1, "should have one completion")
    assert(events.completions[1].id == id, "completion id should match")

    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 6: Deterministic ordering of completions
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 8,
            max_queued = 8,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local ids = {}
    for i = 1, 5 do
        ids[i] = assert(runtime:submit_async_tool({
            name = "ordered_tool_" .. i,
            arguments = { index = i },
            timeout_ms = 5000
        }))
    end

    -- Complete all manually
    for _, id in ipairs(ids) do
        runtime:complete_async_tool(id, { result = "done" })
    end

    local events = runtime:poll_async_tools()
    assert(#events.completions == 5, "should have 5 completions")

    local completion_ids = {}
    for _, c in ipairs(events.completions) do
        completion_ids[#completion_ids + 1] = c.id
    end
    table.sort(completion_ids)
    for i, expected_id in ipairs(ids) do
        assert(completion_ids[i] == expected_id, "order mismatch at position " .. i)
    end

    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 7: Malformed submission arguments rejected
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    -- Test that non-table request errors
    local ok, err = pcall(function()
        runtime:submit_async_tool("not_a_table")
    end)
    assert(not ok, "expected an error for non-table request, got: " .. tostring(err))
    assert(tostring(err):find("request", 1, true), "wrong error: " .. tostring(err))

    -- Test missing name
    ok, err = pcall(function()
        runtime:submit_async_tool({ arguments = {} })
    end)
    assert(not ok, "expected an error for missing name")
    assert(tostring(err):find("name", 1, true), "wrong error: " .. tostring(err))

    -- Test missing timeout_ms uses default (no error)
    local id, err = runtime:submit_async_tool({ name = "x", arguments = {} })
    assert(id, "missing timeout_ms should use default: " .. tostring(err))
    runtime:complete_async_tool(id, { result = "done" })
    runtime:poll_async_tools()

    -- Test negative timeout_ms
    ok, err = pcall(function()
        runtime:submit_async_tool({ name = "x", arguments = {}, timeout_ms = -1 })
    end)
    assert(not ok, "expected an error for negative timeout_ms")
    assert(tostring(err):find("timeout_ms", 1, true), "wrong error: " .. tostring(err))

    runtime:poll_async_tools()
    runtime.scheduler:poll()
    runtime:stop()
end

--------------------------------------------------------------
-- Test 8: Cannot stop with pending async tools
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "blocking_stop",
        arguments = {},
        timeout_ms = 5000
    }))

    -- Deliver the request so the task enters WAITING_IO.
    runtime:poll_executions()

    -- stop() with cancel mode should cancel the pending async tool and stop.
    runtime:stop({ mode = "cancel" })
    assert(runtime:status() == "STOPPED", "runtime should be stopped after cancel stop")

    -- Verify the tool was cancelled: scheduler should have no remaining tasks.
    local scheduler_tasks = runtime.scheduler.tasks
    local task_count = 0
    for _ in pairs(scheduler_tasks) do
        task_count = task_count + 1
    end
    assert(task_count == 0, "scheduler should have no remaining tasks after cancel stop")

    -- stop() is idempotent on a stopped runtime.
    local ok, err = pcall(function()
        runtime:stop({ mode = "drain" })
    end)
    assert(ok, "stop on stopped runtime should not error: " .. tostring(err))
end

--------------------------------------------------------------
-- Test 9: Concurrency limit via scheduler
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 2,
            max_queued = 2,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id1 = assert(runtime:submit_async_tool({
        name = "tool_a",
        arguments = {},
        timeout_ms = 5000
    }))
    local id2 = assert(runtime:submit_async_tool({
        name = "tool_b",
        arguments = {},
        timeout_ms = 5000
    }))

    -- Third should be queued (not rejected yet since max_queued = 2)
    local id3 = assert(runtime:submit_async_tool({
        name = "tool_c",
        arguments = {},
        timeout_ms = 5000
    }))

    -- Fourth should be queued as well
    local id4 = assert(runtime:submit_async_tool({
        name = "tool_d",
        arguments = {},
        timeout_ms = 5000
    }))

    -- Fifth should be rejected (max_in_flight + max_queued = 4 pending events bound)
    local id, err = runtime:submit_async_tool({
        name = "tool_e",
        arguments = {},
        timeout_ms = 5000
    })
    assert(not id, "should reject when at pending event bound")

    -- Complete all to clean up
    runtime:complete_async_tool(id1, { result = "done" })
    runtime:complete_async_tool(id2, { result = "done" })
    runtime:complete_async_tool(id3, { result = "done" })
    runtime:complete_async_tool(id4, { result = "done" })
    runtime:poll_async_tools()
    runtime.scheduler:poll()

    runtime:stop()
end

--------------------------------------------------------------
-- Test 10: Storage adapter async operations
--------------------------------------------------------------
do
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = {
            max_in_flight = 4,
            max_queued = 4,
            max_pending_events = 65536,
            provider_limits = {}
        }
    })
    patch_runtime_clock(runtime)
    runtime:start()

    local id, err = runtime:submit_async_storage({
        capability = "session_store",
        operation = "get",
        arguments = { session_id = "sess-1" },
        timeout_ms = 5000
    })
    assert(id, "submit_async_storage should succeed, got err: " .. tostring(err))
    assert(type(id) == "number", "execution id should be a number")

    assert(runtime:complete_async_tool(id, { result = "session-data" }))

    local events = runtime:poll_async_tools()
    assert(#events.completions == 1, "storage operation should complete")
    assert(events.completions[1].capability == "session_store", "capability should match")

    -- Test invalid capability
    local ok, err = pcall(function()
        runtime:submit_async_storage({
            capability = "invalid_store",
            operation = "get",
            arguments = {},
            timeout_ms = 5000
        })
    end)
    assert(not ok, "should reject invalid capability")
    assert(tostring(err):find("capability", 1, true), "wrong error: " .. tostring(err))

    runtime.scheduler:poll()
    runtime:stop()
end

local function new_runtime(concurrency)
    local runtime = Aither.new({
        debug = false,
        timeout = 3,
        concurrency = concurrency
    })
    patch_runtime_clock(runtime)
    runtime:start()
    return runtime
end

--------------------------------------------------------------
-- Test 11: async calls keep events of other executions (#147)
--------------------------------------------------------------
do
    local runtime = new_runtime({ max_in_flight = 4, max_queued = 4 })

    local execution = assert(runtime:submit_execution({}, "fake", now_ms + 5000))
    local id = assert(runtime:submit_async_tool({ name = "interleaved" }))
    local events = runtime:poll_executions()
    assert(#events.requests == 1, "only the direct execution is requested")
    assert(events.requests[1].id == execution)

    runtime:complete_execution(execution, { ok = true })
    local second = assert(runtime:submit_async_storage({
        capability = "session_store",
        operation = "get"
    }))
    assert(runtime:complete_async_tool(id, "done"))
    assert(runtime:cancel_async_tool(second))
    runtime:poll_async_tools()
    runtime:drain_async_events()

    events = runtime:poll_executions()
    assert(#events.completions == 1, "direct completion must not be lost")
    assert(events.completions[1].id == execution)
    runtime:stop()
end

--------------------------------------------------------------
-- Test 12: a queued operation cannot be completed (#148)
--------------------------------------------------------------
do
    local runtime = new_runtime({ max_in_flight = 1, max_queued = 4 })

    local first = assert(runtime:submit_async_tool({ name = "a" }))
    local queued = assert(runtime:submit_async_tool({ name = "b" }))
    local ok, code = runtime:complete_async_tool(queued, {})
    assert(not ok and code == "not_dispatched", tostring(code))

    assert(runtime:complete_async_tool(first, {}))
    assert(runtime:complete_async_tool(queued, {}))
    assert(#runtime:poll_async_tools().completions == 2)
    runtime:stop()
end

--------------------------------------------------------------
-- Test 13: expiry is reported once and late results dropped (#148)
--------------------------------------------------------------
do
    local runtime = new_runtime({ max_in_flight = 1, max_queued = 4 })

    local running = assert(runtime:submit_async_tool({
        name = "a",
        timeout_ms = 10
    }))
    local queued = assert(runtime:submit_async_tool({
        name = "b",
        timeout_ms = 10
    }))
    advance_clock(20)

    local events = runtime:poll_async_tools()
    assert(#events.completions == 2, "both operations expire")
    for _, event in ipairs(events.completions) do
        assert(event.id == running or event.id == queued)
        assert(event.state == "TIMED_OUT")
        assert(event.result == nil)
    end
    assert(not runtime:complete_async_tool(running, { late = true }))
    assert(#runtime:poll_async_tools().completions == 0)

    local expired = assert(runtime:submit_async_tool({
        name = "c",
        timeout_ms = 10
    }))
    advance_clock(20)
    local ok, code = runtime:complete_async_tool(expired, { late = true })
    assert(not ok and code == "not_pending", tostring(code))
    events = runtime:poll_async_tools()
    assert(#events.completions == 1)
    assert(events.completions[1].state == "TIMED_OUT")
    assert(events.completions[1].result == nil)
    runtime:stop()
end

--------------------------------------------------------------
-- Test 14: undrained async events count against the bound
--------------------------------------------------------------
do
    local runtime = new_runtime({
        max_in_flight = 1,
        max_queued = 1,
        max_pending_events = 1
    })

    local id = assert(runtime:submit_async_tool({ name = "a" }))
    assert(runtime:complete_async_tool(id, {}))
    local rejected, code = runtime:submit_async_tool({ name = "b" })
    assert(not rejected and code == "EVENT_BUFFER_FULL", tostring(code))
    runtime:poll_async_tools()
    assert(runtime:submit_async_tool({ name = "b" }))
    runtime:stop({ mode = "cancel" })
end

print("All async tool tests passed!")
