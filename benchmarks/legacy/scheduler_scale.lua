local Scheduler = require("aither.core.scheduler")

local DEFAULT_CAPACITIES = { 1, 16, 64, 256, 1024, 10000, 20000 }
local DEFAULT_QUEUE_MULTIPLIER = 2
local FAKE_SERVICE_MIN_MS = 8
local FAKE_SERVICE_VARIATION_MS = 11
local MIN_TIMED_TASKS = 10000
local now_ms = 1

local function parse_options(arguments)
    local capacities = {}
    local queue_multiplier = DEFAULT_QUEUE_MULTIPLIER
    local index = 1
    while index <= #arguments do
        local value = arguments[index]
        if value == "--queue-multiplier" then
            index = index + 1
            queue_multiplier = tonumber(arguments[index])
            if not queue_multiplier
                or queue_multiplier % 1 ~= 0
                or queue_multiplier < 1 then
                error("Queue multiplier must be a positive integer", 0)
            end
        else
            local capacity = tonumber(value)
            if not capacity or capacity % 1 ~= 0 or capacity <= 0 then
                error("In-flight capacities must be positive integers", 0)
            end
            capacities[#capacities + 1] = capacity
        end
        index = index + 1
    end

    if #capacities == 0 then
        capacities = DEFAULT_CAPACITIES
    end
    for _, capacity in ipairs(capacities) do
        if capacity * (queue_multiplier + 1) > 65536 then
            error(
                "Capacity plus queued work must not exceed the 65536 pending-event limit",
                0
            )
        end
    end
    return capacities, queue_multiplier
end

local function percentile(values, percentage)
    if #values == 0 then
        return 0
    end
    local ordered = {}
    for index, value in ipairs(values) do
        ordered[index] = value
    end
    table.sort(ordered)
    local rank = math.max(1, math.ceil(#ordered * percentage / 100))
    return ordered[rank]
end

local function rate(operations, seconds)
    if seconds <= 0 then
        return 0
    end
    return operations / seconds
end

local function service_delay_ms(execution_id)
    return FAKE_SERVICE_MIN_MS
        + ((execution_id * 17) % FAKE_SERVICE_VARIATION_MS)
end

local function run_scenario(capacity, queue_multiplier)
    local queue_capacity = capacity * queue_multiplier
    local submitted_per_run = capacity + queue_capacity
    local repetitions = math.max(1, math.ceil(MIN_TIMED_TASKS / submitted_per_run))
    local request_body = string.rep("x", 64)

    collectgarbage("collect")
    local scheduler = Scheduler.new({
        max_in_flight = capacity,
        max_queued = queue_capacity,
        max_pending_events = submitted_per_run,
        provider_limits = { fake = capacity },
        clock = function()
            return now_ms
        end
    })
    collectgarbage("collect")
    local baseline_kib = collectgarbage("count")

    local accepted = 0
    local completed_count = 0
    local peak_in_flight = 0
    local peak_queued = 0
    local queue_waits = {}
    local end_to_end_latencies = {}
    local submit_cpu_seconds = 0
    local drive_cpu_seconds = 0
    local elapsed_virtual_ms = 0
    local pending_heap_kib = 0

    for repetition = 1, repetitions do
        local start_ms = now_ms
        local pending = {}
        local completed_this_run = 0
        local started_this_run = 0

        local function schedule_requests(requests)
            for _, request in ipairs(requests) do
                started_this_run = started_this_run + 1
                queue_waits[#queue_waits + 1] = now_ms - start_ms
                pending[request.id] = now_ms + service_delay_ms(request.id)
            end
            peak_in_flight = math.max(peak_in_flight, scheduler.in_flight_count)
            peak_queued = math.max(peak_queued, scheduler.queued_count)
        end

        local submit_started = os.clock()
        for sequence = 1, submitted_per_run do
            local request_number = (repetition - 1) * submitted_per_run + sequence
            local id, reason = scheduler:submit(
                {
                    sequence = request_number,
                    body = string.format("%08d:%s", request_number, request_body)
                },
                "fake",
                start_ms + 60000,
                request_number
            )
            assert(id, reason)
            accepted = accepted + 1
            peak_in_flight = math.max(peak_in_flight, scheduler.in_flight_count)
            peak_queued = math.max(peak_queued, scheduler.queued_count)
        end
        submit_cpu_seconds = submit_cpu_seconds + os.clock() - submit_started

        local events = scheduler:poll()
        assert(#events.cancellations == 0)
        assert(#events.completions == 0)
        schedule_requests(events.requests)
        events = nil
        if repetition == 1 then
            collectgarbage("collect")
            pending_heap_kib = collectgarbage("count") - baseline_kib
        end

        local drive_started = os.clock()
        while completed_this_run < submitted_per_run do
            local next_due_ms
            for _, due_ms in pairs(pending) do
                if not next_due_ms or due_ms < next_due_ms then
                    next_due_ms = due_ms
                end
            end
            assert(next_due_ms, "fake transport has no pending completion")
            now_ms = next_due_ms

            local ready_ids = {}
            for id, due_ms in pairs(pending) do
                if due_ms <= now_ms then
                    ready_ids[#ready_ids + 1] = id
                end
            end
            assert(#ready_ids > 0, "virtual time did not advance to a completion")
            table.sort(ready_ids)

            for _, id in ipairs(ready_ids) do
                pending[id] = nil
                local state = scheduler:complete(id, { accepted = true })
                assert(state == "SUCCEEDED")
                end_to_end_latencies[#end_to_end_latencies + 1] = now_ms - start_ms
                completed_count = completed_count + 1
                completed_this_run = completed_this_run + 1
                peak_in_flight = math.max(peak_in_flight, scheduler.in_flight_count)
                peak_queued = math.max(peak_queued, scheduler.queued_count)
            end

            events = scheduler:poll()
            assert(#events.cancellations == 0)
            assert(#events.completions == #ready_ids)
            for _, completion in ipairs(events.completions) do
                assert(completion.state == "SUCCEEDED")
            end
            schedule_requests(events.requests)
            events = nil
        end
        drive_cpu_seconds = drive_cpu_seconds + os.clock() - drive_started
        elapsed_virtual_ms = elapsed_virtual_ms + (now_ms - start_ms)
        assert(started_this_run == submitted_per_run)
        assert(scheduler.in_flight_count == 0 and scheduler.queued_count == 0)
    end

    assert(completed_count == accepted)
    assert(peak_in_flight == capacity)
    assert(peak_queued == queue_capacity)

    local queue_p50_ms = percentile(queue_waits, 50)
    local queue_p95_ms = percentile(queue_waits, 95)
    local queue_p99_ms = percentile(queue_waits, 99)
    local latency_p50_ms = percentile(end_to_end_latencies, 50)
    local latency_p95_ms = percentile(end_to_end_latencies, 95)
    local latency_p99_ms = percentile(end_to_end_latencies, 99)
    local submit_ops_per_cpu_second = rate(accepted, submit_cpu_seconds)
    local completion_ops_per_cpu_second = rate(completed_count, drive_cpu_seconds)
    local completed_per_virtual_second = rate(
        completed_count,
        elapsed_virtual_ms / 1000
    )

    queue_waits = nil
    end_to_end_latencies = nil
    scheduler = nil
    collectgarbage("collect")
    local cleanup_heap_delta_kib = collectgarbage("count") - baseline_kib

    print(string.format(
        "%d,%d,%d,%d,%d,%d,%d,%.6f,%.6f,%d,%.1f,%.1f,%.1f,%d,%d,%d,%d,%d,%d,%.3f,%.1f,%.3f",
        capacity,
        queue_capacity,
        repetitions,
        accepted,
        completed_count,
        peak_in_flight,
        peak_queued,
        submit_cpu_seconds,
        drive_cpu_seconds,
        elapsed_virtual_ms,
        submit_ops_per_cpu_second,
        completion_ops_per_cpu_second,
        completed_per_virtual_second,
        queue_p50_ms,
        queue_p95_ms,
        queue_p99_ms,
        latency_p50_ms,
        latency_p95_ms,
        latency_p99_ms,
        pending_heap_kib,
        pending_heap_kib * 1024 / submitted_per_run,
        cleanup_heap_delta_kib
    ))
end

local capacities, queue_multiplier = parse_options(arg)
print(
    "# Deterministic fake transport; service delays are 8-18 virtual ms; "
        .. "CPU timings use os.clock; heap includes scheduler and fake-driver state"
)
print(
    "max_in_flight,queue_capacity,repetitions,submitted,completed,"
        .. "peak_in_flight,peak_queued,"
        .. "submit_cpu_seconds,drive_cpu_seconds,elapsed_virtual_ms,"
        .. "submit_ops_per_cpu_second,completion_ops_per_cpu_second,"
        .. "completed_per_virtual_second,queue_wait_p50_ms,queue_wait_p95_ms,"
        .. "queue_wait_p99_ms,latency_p50_ms,latency_p95_ms,latency_p99_ms,"
        .. "pending_heap_kib,bytes_per_execution,cleanup_heap_delta_kib"
)

for _, capacity in ipairs(capacities) do
    run_scenario(capacity, queue_multiplier)
end
