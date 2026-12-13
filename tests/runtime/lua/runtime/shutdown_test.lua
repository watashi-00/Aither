package.path = "C:/Users/nova2/Projects/Aither/src/?.lua;C:/Users/nova2/Projects/Aither/src/?/init.lua;;" .. package.path
package.cpath = "C:/Users/nova2/Projects/Aither/build/native/lua/?.dll;;" .. package.cpath
local Aither = require("aither")
local NativeTransport = require("aither.transport.native")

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

local passed = 0
local failed = 0

local function assert(condition, message)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. tostring(message))
    end
end

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error but none was raised")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

----------------------------------------------------------------------
-- Test 1: stop with drain mode when idle (no-op success)
----------------------------------------------------------------------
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
    runtime:stop({ mode = "drain" })
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED after drain stop")
end

----------------------------------------------------------------------
-- Test 2: stop with cancel mode when idle (no-op success)
----------------------------------------------------------------------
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
    runtime:stop({ mode = "cancel" })
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED after cancel stop")
end

----------------------------------------------------------------------
-- Test 3: stop is idempotent (calling twice does not error)
----------------------------------------------------------------------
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
    runtime:stop({ mode = "drain" })
    local ok, err = pcall(function()
        runtime:stop({ mode = "drain" })
    end)
    assert(ok, "stop on stopped runtime should not error: " .. tostring(err))
    assert(runtime:status() == "STOPPED", "runtime should remain STOPPED")
end

----------------------------------------------------------------------
-- Test 4: stop with cancel mode cancels a queued async tool
----------------------------------------------------------------------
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

    -- Deliver the request so the task enters WAITING_IO.
    local events = runtime:poll_executions()
    -- Verify the task was accepted by checking pending async tools.
    local pending = runtime.async_tools:pending_list()
    assert(#pending == 1, "should have one pending async tool")

    -- Cancel mode should cancel the in-flight execution.
    runtime:stop({ mode = "cancel" })

    -- After cancel, the scheduler should have no remaining tasks.
    local scheduler_tasks = runtime.scheduler.tasks
    local task_count = 0
    for _ in pairs(scheduler_tasks) do
        task_count = task_count + 1
    end
    assert(task_count == 0, "scheduler should have no remaining tasks after cancel stop")
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED")
end

----------------------------------------------------------------------
-- Test 5: stop with drain mode completes an active execution
----------------------------------------------------------------------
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
    -- Use real monotonic time so a bounded drain deadline can expire.
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "slow_host_tool",
        arguments = { x = 1 },
        timeout_ms = 5000
    }))

    runtime:poll_executions()

    -- The host never completes this tool, so drain stops once its deadline
    -- expires and cancels the in-flight work.
    runtime:stop({ mode = "drain", timeout = 0.05 })
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED")
end

----------------------------------------------------------------------
-- Test 6: stop with drain mode when an in-flight task never completes
----------------------------------------------------------------------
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
    -- Use real monotonic time so the drain deadline can expire during stop().
    runtime:start()

    local id = assert(runtime:submit_async_tool({
        name = "slow_host_tool",
        arguments = { x = 1 },
        timeout_ms = 5000
    }))

    -- Deliver the request so the task enters WAITING_IO.
    runtime:poll_executions()

    local start_ms = NativeTransport.monotonic_ms()
    runtime:stop({ mode = "drain", timeout = 0.05 })
    local elapsed_ms = NativeTransport.monotonic_ms() - start_ms

    assert(elapsed_ms >= 40, "drain should respect the timeout, waited " .. tostring(elapsed_ms) .. " ms")
    local scheduler_tasks = runtime.scheduler.tasks
    local task_count = 0
    for _ in pairs(scheduler_tasks) do
        task_count = task_count + 1
    end
    assert(task_count == 0, "scheduler should have no remaining tasks after drain stop")
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED")
end

----------------------------------------------------------------------
-- Drain stop with no timeout and an idle scheduler returns immediately.
----------------------------------------------------------------------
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
    runtime:stop({ mode = "drain" })
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED after drain stop")
end

----------------------------------------------------------------------
-- Test 7: invalid mode errors
----------------------------------------------------------------------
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
    assert_error(function()
        runtime:stop({ mode = "bogus" })
    end, "stop mode must be")
end

----------------------------------------------------------------------
-- Test 8: invalid timeout errors
----------------------------------------------------------------------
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
    assert_error(function()
        runtime:stop({ timeout = -1 })
    end, "stop timeout must be")
end

----------------------------------------------------------------------
-- stop accepts a timeout when concurrency is not configured
----------------------------------------------------------------------
do
    local runtime = Aither.new({ debug = false, timeout = 3 })
    runtime:start()
    runtime:stop({ timeout = 1 })
    assert(runtime:status() == "STOPPED", "runtime should be STOPPED")
    runtime:stop({ timeout = 1 })
end

----------------------------------------------------------------------
-- destroy_all closes active Aitheron streams and reports close failures
----------------------------------------------------------------------
do
    local Agents = require("aither.core.agents")
    local manager = Agents.new(2, nil, 3, 3, 1)
    local closed = 0
    manager.active_streams[1] = {
        close = function()
            closed = closed + 1
            manager.active_streams[1] = nil
        end
    }
    manager.active_streams[2] = {
        close = function()
            error("close boom")
        end
    }
    local failure = manager:destroy_all()
    assert(closed == 1, "active stream should be closed")
    assert(failure and failure:find("close boom", 1, true), tostring(failure))
    assert(next(manager.active_streams) == nil, "no streams should remain")
end

print(string.format("Results: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
