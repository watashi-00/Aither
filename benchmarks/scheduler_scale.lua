local Scheduler = require("aither.core.scheduler")

local DEFAULT_COUNTS = { 1, 16, 64, 256, 1024, 10000, 20000 }
local now_ms = 1

local function parse_counts(arguments)
    if #arguments == 0 then
        return DEFAULT_COUNTS
    end

    local counts = {}
    for _, value in ipairs(arguments) do
        local count = tonumber(value)
        if not count or count % 1 ~= 0 or count <= 0 then
            error("Execution counts must be positive integers", 0)
        end
        counts[#counts + 1] = count
    end
    return counts
end

local function run_scenario(execution_count)
    collectgarbage("collect")
    local shared_request = { method = "POST", body = "fake request payload" }
    local scheduler = Scheduler.new({
        max_in_flight = execution_count,
        max_queued = 0,
        max_pending_events = execution_count,
        provider_limits = { fake = execution_count },
        clock = function()
            return now_ms
        end
    })
    collectgarbage("collect")
    local baseline_kib = collectgarbage("count")

    local submit_started = os.clock()
    for agent_id = 1, execution_count do
        local id, reason = scheduler:submit(
            shared_request,
            "fake",
            now_ms + 60000,
            agent_id
        )
        assert(id, reason)
    end
    local submit_seconds = os.clock() - submit_started

    local events = scheduler:poll()
    assert(#events.requests == execution_count)
    local fake_pending = {}
    for _, request in ipairs(events.requests) do
        fake_pending[request.id] = true
    end
    events = nil
    collectgarbage("collect")
    local in_flight_kib = collectgarbage("count") - baseline_kib

    local complete_started = os.clock()
    for id in pairs(fake_pending) do
        scheduler:complete(id, { accepted = true })
    end
    local complete_seconds = os.clock() - complete_started
    events = scheduler:poll()
    assert(#events.completions == execution_count)
    fake_pending = nil
    events = nil
    collectgarbage("collect")
    local cleanup_kib = collectgarbage("count") - baseline_kib

    print(string.format(
        "%d,%.6f,%.6f,%.3f,%.1f,%.3f",
        execution_count,
        submit_seconds,
        complete_seconds,
        in_flight_kib,
        in_flight_kib * 1024 / execution_count,
        cleanup_kib
    ))
end

print("# Deterministic fake transport; Lua GC heap only, not sockets or RSS")
print("in_flight,submit_seconds,complete_seconds,in_flight_heap_kib,bytes_per_execution,cleanup_heap_delta_kib")
for _, count in ipairs(parse_counts(arg)) do
    run_scenario(count)
end
