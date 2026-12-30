-- Deterministic performance budgets (issue #258 counted baseline).
--
-- Timing thresholds flake on shared runners, so this suite gates the
-- quantities that do not depend on machine speed: the native pool
-- headroom that keeps sustained async turns from failing with
-- transport QUEUE_FULL, the shared array shape tag, the string keys
-- one seeded turn crosses from Lua to the SDK, and the retained Lua
-- heap per seeded resident. A regression in any of them is a counted
-- change, not a timing sample.

local pool_arguments = nil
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
            return 0
        end,
        new_worker_pool = function(worker_count, max_tasks, max_pending_events)
            pool_arguments = {
                worker_count = worker_count,
                max_tasks = max_tasks,
                max_pending_events = max_pending_events
            }
            return pool
        end
    }
end

local Aither = require("aither")
local Array = require("aither.utils.array")
local JSON = require("aither.codecs.json")

-- Shared array shape tag: every marked array carries the same
-- metatable, including JSON arrays, so marking allocates nothing.
assert(getmetatable(Array.mark({})) == Array.metatable)
assert(getmetatable(JSON.array({})) == Array.metatable)
assert(Array.is_marked(JSON.array({})))
assert(JSON.is_array(Array.mark({})))
assert(JSON.encode({ events = Array.mark({}) }) == '{"events":[]}')

local provider = {
    supports_worker_transport = true,
    chat = function()
        error("The synchronous chat path must not run")
    end,
    chat_stream = function()
        local step = 0
        return {
            next = function()
                step = step + 1
                if step == 1 then
                    return {
                        type = "delta",
                        content = "Benchmark reply: the resident "
                            .. "conversation is working as expected."
                    }
                end
                return {
                    type = "completed",
                    response = {
                        message = {
                            role = "assistant",
                            content = "Benchmark reply: the resident "
                                .. "conversation is working as expected."
                        },
                        model = "fake-model",
                        finish_reason = "stop",
                        usage = {
                            prompt_tokens = 32,
                            completion_tokens = 12,
                            total_tokens = 44
                        }
                    }
                }
            end,
            close = function() end
        }
    end
}

local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 4,
    timeout = 5,
    total_timeout = 10,
    chat_provider = provider,
    concurrency = {
        max_in_flight = 4,
        max_queued = 8,
        worker_count = 4
    }
})
runtime:start()
local aitheron_id = runtime:create_aitheron({
    name = "resident-0",
    instructions = string.rep("x", 256)
})
local execution_id = assert(runtime:submit_aitheron_chat_stream(
    aitheron_id,
    {
        role = "user",
        content = "[seed] Resident 0: confirm you are ready "
            .. "for the benchmark."
    },
    {}
))

-- The native pool holds twice max_in_flight tasks: started
-- executions plus completing ones whose native task has not
-- observed EOF or cancellation yet. At exactly max_in_flight,
-- sustained replacements fail with transport QUEUE_FULL.
assert(pool_arguments ~= nil, "worker pool was not created")
assert(pool_arguments.worker_count == 4,
    "worker_count " .. tostring(pool_arguments.worker_count))
assert(pool_arguments.max_tasks == 8,
    "max_tasks " .. tostring(pool_arguments.max_tasks)
        .. " must leave completing-task headroom over max_in_flight")

local events = runtime:poll_executions()
assert(#events.completions == 1)
assert(events.completions[1].id == execution_id)
assert(events.completions[1].state == "SUCCEEDED")

-- Counted baseline: string keys in the wait result for one seeded
-- turn (delta plus completed). The response crosses twice, in the
-- completion result and in the completed stream event; that
-- duplication is part of the counted baseline issue #258 tracks.
-- The budget is the current count: growing it needs a deliberate
-- update here and in docs/performance.md.
local function count_string_keys(value)
    if type(value) ~= "table" then
        return 0
    end
    local total = 0
    for key, entry in pairs(value) do
        if type(key) == "string" then
            total = total + 1
        end
        total = total + count_string_keys(entry)
    end
    return total
end

local wait_keys = count_string_keys(events)
assert(wait_keys == 37,
    "seeded turn wait result carries " .. wait_keys
        .. " string keys, budget is 37")

-- Observability snapshot arrays share the shape tag.
local snapshot = runtime:usage_snapshot()
assert(getmetatable(snapshot.by_provider_model) == Array.metatable)
assert(getmetatable(snapshot.by_aitheron) == Array.metatable)
local batch = runtime:poll_observability_events()
assert(getmetatable(batch.events) == Array.metatable)

runtime:stop()
assert(pool.closed)

-- Retained Lua heap per seeded resident, differential shape:
-- unique 256-character instructions plus one seeded turn. The heap
-- delta after a full collection is deterministic for a given Lua
-- build, so the budget gates retained-state growth without timing.
local function instructions(index)
    local base = "You are resident assistant number " .. index
        .. ". Answer briefly and stay in character. "
    local repeated = string.rep(base, 4)
    local cut = repeated:sub(1, math.min(256, #repeated))
    return cut .. string.rep(".", 256 - #cut)
end

local sync_provider = { model = "fake-model" }
function sync_provider:chat()
    return {
        message = {
            role = "assistant",
            content = "Benchmark reply: the resident conversation "
                .. "is working as expected."
        },
        model = "fake-model",
        finish_reason = "stop",
        usage = {
            prompt_tokens = 32,
            completion_tokens = 12,
            total_tokens = 44
        }
    }
end

-- The differential scale, so fixed Runtime structures and table
-- capacity growth amortize the same way as the published shape.
local residents = 10000
local heap_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = residents,
    timeout = 5,
    total_timeout = 10,
    chat_provider = sync_provider
})
heap_runtime:start()
heap_runtime:chat({ { role = "user", content = "[turn] warmup" } })
collectgarbage("collect")
collectgarbage("collect")
local heap_before_kib = collectgarbage("count")
local ids = {}
for index = 1, residents do
    ids[index] = heap_runtime:create_aitheron({
        name = "resident-" .. (index - 1),
        instructions = instructions(index - 1)
    })
end
for index = 1, residents do
    heap_runtime:aitheron_chat(ids[index], {
        role = "user",
        content = "[seed] Resident " .. (index - 1)
            .. ": confirm you are ready for the benchmark."
    })
end
collectgarbage("collect")
collectgarbage("collect")
local heap_after_kib = collectgarbage("count")
local heap_bytes_per_resident =
    (heap_after_kib - heap_before_kib) * 1024 / residents
assert(heap_bytes_per_resident <= 1500,
    string.format(
        "retained Lua heap %.1f B per seeded resident exceeds "
            .. "the 1500 B budget",
        heap_bytes_per_resident))
heap_runtime:stop()

print(string.format(
    "perf_budget_test ok (wait_keys=%d heap_b_per_resident=%.1f)",
    wait_keys, heap_bytes_per_resident))
