#!/usr/bin/env lua
--[[
Capacity characterization workload (issue #186).

One scenario per process, driven by capacity_benchmark.py, which owns the
controlled loopback provider server, samples process RSS, and writes the
report. This script emits one JSON object per line on stdout:

    {"event":"phase","name":"residents_created","lua_heap_kib":...}
    {"event":"result","scenario":"worker_sweep", ...measurements...}

After a phase line the script blocks reading one line from stdin, so the
orchestrator can sample steady-state RSS before releasing it. Run it through
the orchestrator; running it directly requires answering each phase line
with a newline.

Scenarios:
    resident     Create N resident Aitherons, report retained Lua heap.
    sync_mixed   Synchronous chat, streaming, host-tool loop, and retrieval
                 against the deterministic fake providers (no network).
    worker_sweep Concurrent Aitheron chat streams through the native worker
                 pool against the controlled loopback provider.
    long_stream  Same path with a long, slow stream shape (issue #105):
                 aggregate delivered chunks per second, first-delta
                 latency, and owner-thread polling CPU. The optional
                 --poll-interval-ms sleeps between polls instead of
                 busy-polling, which separates polling CPU from
                 transport cost.
    worker_pool_rss
                 RSS barriers before the pool exists and with the pool
                 created and idle at a given worker count (issue #105).
                 Busy-pool RSS is the peak RSS of the long_stream runs.
    overload     Submit past max_in_flight + max_queued, observe rejections,
                 then probe recovery latency and retained heap.
    cancel       Cancel queued and in-flight worker-pool executions.

The fake chat provider does not support the worker transport
(supports_worker_transport = false), so worker-pool scenarios use the
Ollama adapter against a loopback server with deterministic delays. That
measures the real scheduler, native pool, sockets, and HTTP parsing with
provider latency held constant; it does not measure model inference.
]]
local Aither = require("aither")
local JSON = require("aither.codecs.json")

----------------------------------------------------------------------
-- Arguments and output protocol
----------------------------------------------------------------------
local function parse_arguments(arguments)
    local config = {}
    local index = 1
    while index <= #arguments do
        local token = arguments[index]
        if token:sub(1, 2) ~= "--" then
            error("unexpected argument: " .. token, 0)
        end
        local value = arguments[index + 1]
        if value == nil then
            error("missing value for " .. token, 0)
        end
        config[token:sub(3):gsub("-", "_")] = value
        index = index + 2
    end
    return config
end

local function number_option(config, name, default)
    local raw = config[name]
    if raw == nil then
        return default
    end
    local value = tonumber(raw)
    if value == nil then
        error("--" .. name:gsub("_", "-") .. " must be a number", 0)
    end
    return value
end

local function emit(payload)
    io.stdout:write(JSON.encode(payload), "\n")
    io.stdout:flush()
end

local function heap_kib()
    collectgarbage("collect")
    return collectgarbage("count")
end

-- Phase barrier: report, then wait for the orchestrator to sample RSS and
-- release this process with one stdin line. EOF also releases, so a direct
-- run with closed stdin does not hang.
local function phase(name, extra)
    local payload = { event = "phase", name = name, lua_heap_kib = heap_kib() }
    if extra then
        for key, value in pairs(extra) do
            payload[key] = value
        end
    end
    emit(payload)
    io.stdin:read("*l")
end

----------------------------------------------------------------------
-- Statistics
----------------------------------------------------------------------
local function percentile(sorted, percentage)
    if #sorted == 0 then
        return 0
    end
    local index = math.max(1, math.ceil(#sorted * percentage / 100.0))
    return sorted[index]
end

local function summarize(values)
    local sorted = {}
    local total = 0
    for index, value in ipairs(values) do
        sorted[index] = value
        total = total + value
    end
    table.sort(sorted)
    return {
        count = #sorted,
        min = sorted[1] or 0,
        p50 = percentile(sorted, 50),
        p95 = percentile(sorted, 95),
        p99 = percentile(sorted, 99),
        max = sorted[#sorted] or 0,
        mean = #sorted > 0 and total / #sorted or 0
    }
end

----------------------------------------------------------------------
-- Resident Aitherons (RSS is sampled by the orchestrator at the barrier)
----------------------------------------------------------------------
local INSTRUCTION_TEMPLATE = "Benchmark instructions for resident %d. "
    .. string.rep("Unique instruction payload. ", 8)

local function scenario_resident(config)
    local residents = number_option(config, "residents", 1000)
    local profile = config.profile or "instructions"
    local FakeChat = require("aither.providers.fake.chat")
    local provider = FakeChat.new({
        on_exhausted = "repeat_last",
        script = { { content = "synthetic reply" } }
    })
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = math.max(residents, 1),
        max_aitheron_history_turns = 100,
        debug = false,
        timeout = 5,
        total_timeout = 10,
        chat_provider = provider
    })
    runtime:start()
    phase("runtime_started", { residents = 0 })

    local ids = {}
    local started = os.clock()
    for index = 1, residents do
        local resident_config = { name = "resident-" .. index }
        if profile == "instructions" or profile == "history" then
            resident_config.instructions = string.format(
                INSTRUCTION_TEMPLATE, index)
        end
        ids[index] = runtime:create_aitheron(resident_config)
    end
    local create_seconds = os.clock() - started
    if profile == "history" then
        for index = 1, residents do
            runtime:aitheron_chat(ids[index], {
                role = "user",
                content = "question-" .. index
            })
        end
        provider:reset()
    end
    phase("residents_created", { residents = residents })

    local result = {
        event = "result",
        scenario = "resident",
        residents = residents,
        profile = profile,
        create_seconds = create_seconds,
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

----------------------------------------------------------------------
-- Synchronous mixed load against the fake providers
----------------------------------------------------------------------
-- One cycle consumes exactly eight scripted steps: four chat replies, two
-- streamed replies, one tool call, and its final answer. Retrieval uses the
-- fake embedding provider and the in-memory vector store and consumes no
-- chat steps. The provider is reset at each batch boundary, which also
-- clears its recorded-call log so fake-provider bookkeeping does not grow
-- into the measurement.
local SYNC_CYCLE = {
    chat = 4,
    stream = 2,
    tool = 1,
    retrieve = 1
}

local function sync_script()
    local content = string.rep("deterministic response ", 3)
    local steps = {}
    for _ = 1, SYNC_CYCLE.chat do
        steps[#steps + 1] = { content = content }
    end
    for _ = 1, SYNC_CYCLE.stream do
        steps[#steps + 1] = { content = content, delta_size = 8 }
    end
    steps[#steps + 1] = {
        content = "",
        tool_calls = {
            { name = "get_time", arguments = { zone = "UTC" } }
        }
    }
    steps[#steps + 1] = { content = "the time is 12:00 UTC" }
    return steps
end

local function scenario_sync_mixed(config)
    local batches = number_option(config, "batches", 30)
    local cycles_per_batch = number_option(config, "cycles_per_batch", 20)
    local documents = number_option(config, "documents", 1000)
    local dimensions = number_option(config, "dimensions", 64)

    local FakeChat = require("aither.providers.fake.chat")
    local FakeEmbeddings = require("aither.providers.fake.embeddings")
    local MemoryVectorStore = require("aither.providers.memory.vector_store")
    local provider = FakeChat.new({
        on_exhausted = "repeat_last",
        script = sync_script()
    })
    local runtime = Aither.new({
        debug = false,
        timeout = 5,
        total_timeout = 10,
        chat_provider = provider,
        embedding_provider = FakeEmbeddings.new({ dimensions = dimensions }),
        vector_store = MemoryVectorStore.new({ max_documents = documents }),
        tools = { allow = { "get_time" } }
    })
    runtime:register_tool({
        name = "get_time",
        description = "Get a time",
        input_schema = {
            type = "object",
            properties = { zone = { type = "string" } },
            required = { "zone" }
        },
        handler = function()
            return "12:00 UTC"
        end,
        timeout = 1000
    })
    runtime:start()

    local corpus = {}
    for index = 1, documents do
        corpus[index] = {
            id = "doc-" .. index,
            text = "benchmark document " .. index
                .. " about runtime capacity and scheduling",
            metadata = { source = "capacity-benchmark" }
        }
    end
    local index_started = os.clock()
    runtime:index_documents(corpus)
    local index_seconds = os.clock() - index_started
    corpus = nil
    phase("corpus_indexed", { documents = documents })

    local user_message = { { role = "user", content = "capacity question" } }
    local function run_cycles(cycles, timers)
        for _ = 1, cycles do
            for _ = 1, SYNC_CYCLE.chat do
                local started = os.clock()
                runtime:chat(user_message)
                timers.chat = timers.chat + (os.clock() - started)
            end
            for _ = 1, SYNC_CYCLE.stream do
                local started = os.clock()
                local stream = runtime:chat_stream(user_message)
                local first = stream:next()
                assert(first and first.type == "delta")
                timers.stream_first = timers.stream_first
                    + (os.clock() - started)
                while true do
                    local event = stream:next()
                    if event == nil or event.type == "completed" then
                        break
                    end
                end
                timers.stream_total = timers.stream_total
                    + (os.clock() - started)
            end
            for _ = 1, SYNC_CYCLE.tool do
                local started = os.clock()
                runtime:chat({ { role = "user", content = "what time?" } })
                timers.tool = timers.tool + (os.clock() - started)
            end
            for _ = 1, SYNC_CYCLE.retrieve do
                local started = os.clock()
                local results = runtime:retrieve(
                    "runtime capacity scheduling", { limit = 5 })
                assert(#results == 5)
                timers.retrieve = timers.retrieve + (os.clock() - started)
            end
        end
    end

    local function empty_timers()
        return {
            chat = 0, stream_first = 0, stream_total = 0,
            tool = 0, retrieve = 0
        }
    end

    -- Warmup: JIT-less Lua still warms caches, interned strings, and the
    -- allocator. Excluded from the reported batches.
    run_cycles(20, empty_timers())

    -- Per-operation latency is reported as batch means: os.clock() call
    -- overhead and granularity are the same order as one fake-provider
    -- operation, so single-operation percentiles would mostly measure the
    -- clock. Percentiles below are over batches, stated in the report.
    local per_operation_us = {
        chat = {}, stream_first = {}, stream_total = {},
        tool = {}, retrieve = {}
    }
    local operations_per_batch = {
        chat = SYNC_CYCLE.chat * cycles_per_batch,
        stream_first = SYNC_CYCLE.stream * cycles_per_batch,
        stream_total = SYNC_CYCLE.stream * cycles_per_batch,
        tool = SYNC_CYCLE.tool * cycles_per_batch,
        retrieve = SYNC_CYCLE.retrieve * cycles_per_batch
    }
    local measured_started = os.clock()
    for _ = 1, batches do
        provider:reset()
        local timers = empty_timers()
        run_cycles(cycles_per_batch, timers)
        for name, values in pairs(per_operation_us) do
            values[#values + 1] = timers[name]
                / operations_per_batch[name] * 1000000
        end
    end
    local measured_seconds = os.clock() - measured_started
    local total_operations = 0
    for _, count in pairs(operations_per_batch) do
        total_operations = total_operations + count * batches
    end

    local operations = {}
    for name, values in pairs(per_operation_us) do
        operations[name] = summarize(values)
        operations[name].operations = operations_per_batch[name] * batches
    end
    local result = {
        event = "result",
        scenario = "sync_mixed",
        batches = batches,
        cycles_per_batch = cycles_per_batch,
        documents = documents,
        dimensions = dimensions,
        index_seconds = index_seconds,
        measured_cpu_seconds = measured_seconds,
        total_operations = total_operations,
        operations_per_cpu_second = total_operations / measured_seconds,
        operations = operations,
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

----------------------------------------------------------------------
-- Worker-pool scenarios against the controlled loopback provider
----------------------------------------------------------------------
local NativeTransport = require("aither.transport.native")

local function monotonic_ms()
    return NativeTransport.monotonic_ms()
end

local function make_worker_runtime(config, concurrency, max_residents)
    local OllamaChat = require("aither.providers.ollama.chat")
    local port = number_option(config, "port", nil)
    assert(port, "--port is required for worker-pool scenarios")
    local provider = OllamaChat.new({
        model = "capacity-benchmark-model",
        base_url = "http://127.0.0.1:" .. port
    })
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = max_residents,
        max_aitheron_history_turns = 100,
        debug = false,
        timeout = 10,
        total_timeout = 60,
        chat_provider = provider,
        concurrency = concurrency
    })
    runtime:start()
    return runtime
end

local function bench_content(delay_ms, chunks, chunk_interval_ms)
    return string.format(
        "bench delay_ms=%d chunks=%d chunk_interval_ms=%d",
        delay_ms, chunks, chunk_interval_ms)
end

-- Poll until every tracked execution reaches a terminal completion.
-- Records first-delta and completion times per execution and the peak
-- worker-pool queue depth observed while polling. Polling is a busy loop
-- on the owner thread, which is how the pull-based API is driven; that CPU
-- cost is part of the measured system and is declared in the report.
local function collect(runtime, submitted_at, timeout_ms, poll_interval_ms)
    local first_delta_at = {}
    local completed_at = {}
    local states = {}
    local delta_events = 0
    local poll_iterations = 0
    local cpu_started = os.clock()
    local wall_started = monotonic_ms()
    local remaining = 0
    for _ in pairs(submitted_at) do
        remaining = remaining + 1
    end
    local peak_workers_busy = 0
    local peak_pool_queued = 0
    local deadline = monotonic_ms() + timeout_ms
    while remaining > 0 do
        local events = runtime:poll_executions()
        poll_iterations = poll_iterations + 1
        local now = monotonic_ms()
        for _, item in ipairs(events.stream_events) do
            if item.event and item.event.type == "delta" then
                delta_events = delta_events + 1
                if first_delta_at[item.id] == nil then
                    first_delta_at[item.id] = now
                end
            end
        end
        for _, item in ipairs(events.completions) do
            if submitted_at[item.id] ~= nil
                and completed_at[item.id] == nil then
                completed_at[item.id] = now
                states[item.id] = item.state
                remaining = remaining - 1
            end
        end
        local diagnostics = runtime:concurrency_diagnostics()
        if diagnostics.workers_busy > peak_workers_busy then
            peak_workers_busy = diagnostics.workers_busy
        end
        if diagnostics.pool_queued > peak_pool_queued then
            peak_pool_queued = diagnostics.pool_queued
        end
        if remaining > 0 and now > deadline then
            error("timed out waiting for executions to complete", 0)
        end
        if remaining > 0 and poll_interval_ms and poll_interval_ms > 0 then
            NativeTransport.sleep_ms(poll_interval_ms)
        end
    end
    return {
        first_delta_at = first_delta_at,
        completed_at = completed_at,
        states = states,
        peak_workers_busy = peak_workers_busy,
        peak_pool_queued = peak_pool_queued,
        delta_events = delta_events,
        poll_iterations = poll_iterations,
        -- Process CPU time (os.clock) over the collect loop: the owner
        -- thread polling plus worker-thread transport work. During a
        -- long stream the workers are blocked on the socket, so this is
        -- dominated by the owner thread's polling loop.
        collect_cpu_seconds = os.clock() - cpu_started,
        collect_wall_ms = monotonic_ms() - wall_started
    }
end

local function latency_summary(submitted_at, observed_at)
    local values = {}
    for id, submitted in pairs(submitted_at) do
        if observed_at[id] ~= nil then
            values[#values + 1] = observed_at[id] - submitted
        end
    end
    return summarize(values)
end

local function state_counts(states)
    local counts = {}
    for _, state in pairs(states) do
        counts[state] = (counts[state] or 0) + 1
    end
    return counts
end

local function submit_batch(runtime, agent_ids, content, options)
    local submitted_at = {}
    local rejected = {}
    local started = monotonic_ms()
    for _, agent_id in ipairs(agent_ids) do
        local submitted = monotonic_ms()
        local id, error_code = runtime:submit_aitheron_chat_stream(
            agent_id, { role = "user", content = content }, options)
        if id then
            submitted_at[id] = submitted
        else
            rejected[error_code] = (rejected[error_code] or 0) + 1
        end
    end
    return submitted_at, rejected, monotonic_ms() - started
end

local function create_agents(runtime, count, prefix, instructions)
    local ids = {}
    for index = 1, count do
        local agent_config = { name = prefix .. "-" .. index }
        if instructions then
            agent_config.instructions = string.format(
                INSTRUCTION_TEMPLATE, index)
        end
        ids[index] = runtime:create_aitheron(agent_config)
    end
    return ids
end

local function scenario_worker_sweep(config)
    local workers = number_option(config, "workers", 4)
    local concurrency = number_option(config, "concurrency", 16)
    local delay_ms = number_option(config, "delay_ms", 50)
    local chunks = number_option(config, "chunks", 4)
    local chunk_interval_ms = number_option(config, "chunk_interval_ms", 0)
    local idle_residents = number_option(config, "idle_residents", 0)
    local poll_interval_ms = number_option(config, "poll_interval_ms", 0)

    -- worker_count must not exceed max_in_flight, so a concurrency
    -- below the worker count still configures the full pool.
    local runtime = make_worker_runtime(config, {
        max_in_flight = math.max(concurrency, workers),
        max_queued = 0,
        max_pending_events = math.min(65536,
            math.max(1024, concurrency * (chunks + 2))),
        worker_count = workers
    }, concurrency + idle_residents)
    if idle_residents > 0 then
        create_agents(runtime, idle_residents, "idle", true)
    end
    local agent_ids = create_agents(runtime, concurrency, "sweep", false)
    phase("ready", {
        residents = concurrency + idle_residents,
        workers = workers,
        concurrency = concurrency
    })

    local content = bench_content(delay_ms, chunks, chunk_interval_ms)
    local batch_started = monotonic_ms()
    local submitted_at, rejected, submit_ms = submit_batch(
        runtime, agent_ids, content, { timeout = 10, total_timeout = 60 })
    local collected = collect(
        runtime, submitted_at, 120000, poll_interval_ms)
    local makespan_ms = monotonic_ms() - batch_started
    local diagnostics = runtime:concurrency_diagnostics()

    local result = {
        event = "result",
        scenario = config.scenario,
        workers = workers,
        concurrency = concurrency,
        max_in_flight = math.max(concurrency, workers),
        delay_ms = delay_ms,
        chunks = chunks,
        chunk_interval_ms = chunk_interval_ms,
        idle_residents = idle_residents,
        poll_interval_ms = poll_interval_ms,
        delta_events = collected.delta_events,
        aggregate_chunks_per_second = collected.delta_events
            / (makespan_ms / 1000),
        poll_iterations = collected.poll_iterations,
        poll_iterations_per_second = collected.poll_iterations
            / (collected.collect_wall_ms / 1000),
        collect_cpu_seconds = collected.collect_cpu_seconds,
        collect_wall_ms = collected.collect_wall_ms,
        process_cpu_cores = collected.collect_cpu_seconds
            / (collected.collect_wall_ms / 1000),
        accepted = concurrency - (function()
            local total = 0
            for _, count in pairs(rejected) do
                total = total + count
            end
            return total
        end)(),
        rejected = rejected,
        states = state_counts(collected.states),
        submit_ms = submit_ms,
        makespan_ms = makespan_ms,
        throughput_per_second = concurrency / (makespan_ms / 1000),
        first_delta_ms = latency_summary(
            submitted_at, collected.first_delta_at),
        total_ms = latency_summary(submitted_at, collected.completed_at),
        peak_workers_busy = collected.peak_workers_busy,
        peak_pool_queued = collected.peak_pool_queued,
        queue_wait_ms = diagnostics.queue_wait_ms,
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

local function scenario_overload(config)
    local workers = number_option(config, "workers", 4)
    local max_in_flight = number_option(config, "max_in_flight", 8)
    local max_queued = number_option(config, "max_queued", 8)
    local submissions = number_option(config, "submissions", 32)
    local delay_ms = number_option(config, "delay_ms", 200)
    local probe_concurrency = number_option(config, "probe_concurrency", 4)
    local probe_delay_ms = number_option(config, "probe_delay_ms", 50)

    local runtime = make_worker_runtime(config, {
        max_in_flight = max_in_flight,
        max_queued = max_queued,
        max_pending_events = 4096,
        worker_count = workers
    }, submissions)
    local agent_ids = create_agents(runtime, submissions, "overload", false)
    local probe_ids = {}
    for index = 1, probe_concurrency do
        probe_ids[index] = agent_ids[index]
    end
    local probe_content = bench_content(probe_delay_ms, 4, 0)

    local function probe()
        local submitted_at, rejected = submit_batch(
            runtime, probe_ids, probe_content,
            { timeout = 10, total_timeout = 60 })
        assert(next(rejected) == nil, "recovery probe was rejected")
        local collected = collect(runtime, submitted_at, 60000)
        return latency_summary(submitted_at, collected.completed_at)
    end

    -- Baseline probe, then heap at rest before the overload burst.
    local baseline = probe()
    local heap_before = heap_kib()
    phase("ready", { residents = submissions, workers = workers })

    local content = bench_content(delay_ms, 4, 0)
    local burst_started = monotonic_ms()
    local submitted_at, rejected, submit_ms = submit_batch(
        runtime, agent_ids, content, { timeout = 10, total_timeout = 60 })
    local collected = collect(runtime, submitted_at, 120000)
    local burst_makespan_ms = monotonic_ms() - burst_started
    local diagnostics = runtime:concurrency_diagnostics()

    -- Recovery: the same probe as the baseline, immediately after the
    -- burst drains, plus retained heap and idle diagnostics.
    local recovery = probe()
    local heap_after = heap_kib()
    local idle = runtime:concurrency_diagnostics()

    local accepted = 0
    for _ in pairs(submitted_at) do
        accepted = accepted + 1
    end
    local result = {
        event = "result",
        scenario = "overload",
        workers = workers,
        max_in_flight = max_in_flight,
        max_queued = max_queued,
        submissions = submissions,
        delay_ms = delay_ms,
        accepted = accepted,
        rejected = rejected,
        states = state_counts(collected.states),
        submit_ms = submit_ms,
        burst_makespan_ms = burst_makespan_ms,
        accepted_total_ms = latency_summary(
            submitted_at, collected.completed_at),
        peak_workers_busy = collected.peak_workers_busy,
        peak_pool_queued = collected.peak_pool_queued,
        queue_wait_ms = diagnostics.queue_wait_ms,
        probe_concurrency = probe_concurrency,
        probe_delay_ms = probe_delay_ms,
        baseline_probe_ms = baseline,
        recovery_probe_ms = recovery,
        heap_kib_before = heap_before,
        heap_kib_after = heap_after,
        idle_workers_busy = idle.workers_busy,
        idle_pool_queued = idle.pool_queued,
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

local function wait_workers_busy(runtime, expected, timeout_ms)
    local deadline = monotonic_ms() + timeout_ms
    while monotonic_ms() < deadline do
        runtime:poll_executions()
        if runtime:concurrency_diagnostics().workers_busy == expected then
            return true
        end
    end
    return false
end

local function scenario_cancel(config)
    local workers = number_option(config, "workers", 4)
    local rounds = number_option(config, "rounds", 5)
    local queued_per_round = number_option(config, "queued_per_round", 16)

    local runtime = make_worker_runtime(config, {
        max_in_flight = workers + queued_per_round,
        max_queued = 0,
        max_pending_events = 4096,
        worker_count = workers
    }, workers + queued_per_round)
    local agent_ids = create_agents(
        runtime, workers + queued_per_round, "cancel", false)
    local blocker_ids = {}
    local queued_ids = {}
    for index = 1, workers do
        blocker_ids[index] = agent_ids[index]
    end
    for index = 1, queued_per_round do
        queued_ids[index] = agent_ids[workers + index]
    end
    phase("ready", { residents = #agent_ids, workers = workers })

    -- Queued cancellation: fill every worker with a slow request, queue
    -- more behind them in the native pool, cancel the queued ones, then
    -- cancel the blockers to end the round.
    local queued_cancel_ms = {}
    local inflight_cancel_ms = {}
    local cancel_call_us = {}
    for _ = 1, rounds do
        local blockers = submit_batch(
            runtime, blocker_ids, bench_content(5000, 1, 0),
            { timeout = 10, total_timeout = 30 })
        assert(wait_workers_busy(runtime, workers, 10000),
            "workers did not become busy")
        local queued = submit_batch(
            runtime, queued_ids, bench_content(5000, 1, 0),
            { timeout = 10, total_timeout = 30 })
        runtime:poll_executions()
        local cancel_started_at = {}
        for id in pairs(queued) do
            cancel_started_at[id] = monotonic_ms()
            local call_started = os.clock()
            assert(runtime:cancel_execution(id))
            cancel_call_us[#cancel_call_us + 1] =
                (os.clock() - call_started) * 1000000
        end
        local collected = collect(runtime, queued, 30000)
        for id, started in pairs(cancel_started_at) do
            assert(collected.states[id] == "CANCELLED")
            queued_cancel_ms[#queued_cancel_ms + 1] =
                collected.completed_at[id] - started
        end
        -- In-flight cancellation of the blockers themselves.
        local blocker_cancel_at = {}
        for id in pairs(blockers) do
            blocker_cancel_at[id] = monotonic_ms()
            local call_started = os.clock()
            assert(runtime:cancel_execution(id))
            cancel_call_us[#cancel_call_us + 1] =
                (os.clock() - call_started) * 1000000
        end
        local blocker_result = collect(runtime, blockers, 30000)
        for id, started in pairs(blocker_cancel_at) do
            assert(blocker_result.states[id] == "CANCELLED")
            inflight_cancel_ms[#inflight_cancel_ms + 1] =
                blocker_result.completed_at[id] - started
        end
        assert(wait_workers_busy(runtime, 0, 10000),
            "workers did not return to idle after cancellation")
    end

    -- After cancellation, a normal probe must still complete at baseline
    -- latency: cancelled work must not strand workers or queue slots.
    local probe_ids = {}
    for index = 1, workers do
        probe_ids[index] = agent_ids[index]
    end
    local probe_submitted = submit_batch(
        runtime, probe_ids, bench_content(50, 4, 0),
        { timeout = 10, total_timeout = 30 })
    local probe_collected = collect(runtime, probe_submitted, 30000)

    local result = {
        event = "result",
        scenario = "cancel",
        workers = workers,
        rounds = rounds,
        queued_per_round = queued_per_round,
        queued_cancel_ms = summarize(queued_cancel_ms),
        inflight_cancel_ms = summarize(inflight_cancel_ms),
        cancel_call_us = summarize(cancel_call_us),
        probe_after_cancel_ms = latency_summary(
            probe_submitted, probe_collected.completed_at),
        probe_states = state_counts(probe_collected.states),
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

----------------------------------------------------------------------
-- Idle worker-pool RSS by worker count (issue #105)
----------------------------------------------------------------------
-- The pool is created lazily on the first active stream. One short
-- stream per worker creates it and touches every worker's stack and
-- socket buffers; the barrier after they complete samples RSS with
-- every worker thread alive and idle after use, which is the idle
-- cost a host actually retains. Busy-pool RSS is the peak RSS
-- sampled during the long_stream scenarios.
local function scenario_worker_pool_rss(config)
    local workers = number_option(config, "workers", 4)
    local runtime = make_worker_runtime(config, {
        max_in_flight = math.max(workers, 1),
        max_queued = 0,
        max_pending_events = 1024,
        worker_count = workers
    }, workers)
    local agent_ids = create_agents(runtime, workers, "pool-rss", false)
    phase("before_pool", { workers = workers })

    local submitted_at, rejected = submit_batch(
        runtime, agent_ids, bench_content(10, 1, 0),
        { timeout = 10, total_timeout = 60 })
    assert(next(rejected) == nil, "pool warmup streams were rejected")
    local collected = collect(runtime, submitted_at, 60000)
    assert(wait_workers_busy(runtime, 0, 10000),
        "workers did not return to idle")
    local diagnostics = runtime:concurrency_diagnostics()
    phase("pool_idle", { workers = workers })

    local result = {
        event = "result",
        scenario = "worker_pool_rss",
        workers = workers,
        states = state_counts(collected.states),
        idle_workers_busy = diagnostics.workers_busy,
        idle_pool_queued = diagnostics.pool_queued,
        lua_heap_kib = heap_kib()
    }
    runtime:stop()
    emit(result)
end

----------------------------------------------------------------------
local config = parse_arguments(arg)
local scenarios = {
    resident = scenario_resident,
    sync_mixed = scenario_sync_mixed,
    worker_sweep = scenario_worker_sweep,
    long_stream = scenario_worker_sweep,
    worker_pool_rss = scenario_worker_pool_rss,
    overload = scenario_overload,
    cancel = scenario_cancel
}
local scenario = scenarios[config.scenario or ""]
if not scenario then
    error("unknown --scenario: " .. tostring(config.scenario), 0)
end
scenario(config)
