#!/usr/bin/env lua
--[[
Resident Aitheron capacity benchmark -- direct Lua Runtime path.

Usage:
    lua benchmarks/resident_capacity.lua <scale> <profile> [options]

Arguments:
    scale       Target number of resident Aitherons (positive integer).
    profile     Workload profile:
        empty             Create only; no instructions, no history.
        instructions      Create with unique instructions; no history.
        history_one_turn  Create with one completed synthetic chat turn.
        functional        Create with instructions + one completed chat turn,
                          then a second operation to verify the resident remains
                          functional.
        operations        Functional residents plus additional synthetic chat
                          operations on every resident.

Options:
    --batch-size N        Creation/operation batch size (default: 1000).
    --validate-sample N   Number of residents sampled for state-isolation checks
                          (default: 300).
    --output csv|json     Output format (default: csv).
    --lua-path            Lua module search path override.

The script reports one CSV/JSON row per phase (create, operation, lookup,
destroy, cleanup) plus machine and configuration metadata. It is designed to be
run once per scale/profile combination by the Python orchestrator.

This script does not modify Runtime behavior, C Shim limits, or SDK behavior.
]]
local Aither = require("aither")

local Validation = require("aither.utils.validation")

local DEFAULT_BATCH_SIZE = 1000
local DEFAULT_VALIDATE_SAMPLE = 300
local INSTRUCTION_TEMPLATE = "Benchmark instructions for resident %d. " ..
    string.rep("Unique instruction payload. ", 8)

local PROFILES = {
    empty = true,
    instructions = true,
    history_one_turn = true,
    functional = true,
    operations = true
}

----------------------------------------------------------------------
-- Argument parsing
----------------------------------------------------------------------
local function parse_arguments(arguments)
    local config = {
        scale = nil,
        profile = nil,
        batch_size = DEFAULT_BATCH_SIZE,
        validate_sample = DEFAULT_VALIDATE_SAMPLE,
        output = "csv",
        lua_path = nil
    }

    local index = 1
    while index <= #arguments do
        local token = arguments[index]
        if token == "--batch-size" then
            index = index + 1
            config.batch_size = tonumber(arguments[index])
        elseif token == "--validate-sample" then
            index = index + 1
            config.validate_sample = tonumber(arguments[index])
        elseif token == "--output" then
            index = index + 1
            config.output = arguments[index]
        elseif token == "--lua-path" then
            index = index + 1
            config.lua_path = arguments[index]
        elseif token:sub(1, 1) == "-" then
            error("Unknown option: " .. token, 0)
        elseif config.scale == nil then
            config.scale = tonumber(token)
        elseif config.profile == nil then
            config.profile = token
        else
            error("Unexpected argument: " .. token, 0)
        end
        index = index + 1
    end

    if not config.scale or config.scale % 1 ~= 0 or config.scale <= 0 then
        error("scale must be a positive integer", 0)
    end
    if not config.profile or not PROFILES[config.profile] then
        error("profile must be one of: empty, instructions, history_one_turn, "
            .. "functional, operations", 0)
    end
    if not config.batch_size or config.batch_size % 1 ~= 0 or config.batch_size <= 0 then
        error("--batch-size must be a positive integer", 0)
    end
    if not config.validate_sample or config.validate_sample % 1 ~= 0
        or config.validate_sample < 0 then
        error("--validate-sample must be a non-negative integer", 0)
    end
    if config.output ~= "csv" and config.output ~= "json" then
        error("--output must be csv or json", 0)
    end

    return config
end

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local function percentile(sorted_values, percentage)
    if #sorted_values == 0 then
        return 0
    end
    local ordered = sorted_values
    table.sort(ordered)
    local n = #ordered
    local idx = math.max(1, math.ceil(n * percentage / 100.0))
    return ordered[idx]
end

local function now_seconds()
    return os.clock()
end

local function kib(bytes)
    return bytes / 1024.0
end

----------------------------------------------------------------------
-- Runtime construction
----------------------------------------------------------------------
local function make_runtime(scale)
    local provider_module = require("fixtures.lua.synthetic_chat_provider")
    local provider = provider_module.new({ model = "synthetic-benchmark-model" })

    return Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = scale,
        max_aitheron_history_turns = 100,
        debug = false,
        timeout = 5,
        total_timeout = 10,
        chat_provider = provider
    })
end

----------------------------------------------------------------------
-- Resident creation (batched)
----------------------------------------------------------------------
local function create_residents(runtime, count, profile, batch_size)
    local ids = {}
    local create_started = now_seconds()
    local successes = 0
    local failures = 0
    local rejections = 0

    local base_instructions = profile == "instructions"
        or profile == "functional" or profile == "operations"

    for batch_start = 1, count, batch_size do
        local batch_end = math.min(batch_start + batch_size - 1, count)
        for resident_index = batch_start, batch_end do
            local config = {
                name = string.format("resident-%d", resident_index)
            }
            if base_instructions then
                config.instructions = string.format(INSTRUCTION_TEMPLATE,
                    resident_index)
            end
            local ok, id_or_error = pcall(
                runtime.create_aitheron, runtime, config)
            if ok then
                ids[#ids + 1] = id_or_error
                successes = successes + 1
            else
                local message = tostring(id_or_error)
                if message:find("Maximum number of resident Aitherons") then
                    rejections = rejections + 1
                else
                    failures = failures + 1
                end
            end
        end
    end

    local create_elapsed = now_seconds() - create_started
    return ids, {
        successes = successes,
        failures = failures,
        rejections = rejections,
        elapsed = create_elapsed,
        ops_per_second = (create_elapsed > 0)
            and (successes / create_elapsed) or 0
    }
end

----------------------------------------------------------------------
-- History turn for a single resident
----------------------------------------------------------------------
local function do_history_turn(runtime, id, resident_index)
    local response = runtime:aitheron_chat(id, {
        role = "user",
        content = string.format("question-%d", resident_index)
    })
    return response
end

----------------------------------------------------------------------
-- Operation phase (history turns / chat operations)
----------------------------------------------------------------------
local function operation_phase(runtime, ids, profile, batch_size)
    local operation_started = now_seconds()
    local successes = 0
    local failures = 0
    local rejections = 0
    local completed = 0
    local latencies = {}

    -- Operation count per profile. Each operation is one completed synthetic
    -- chat turn appended to the resident's history.
    local operation_count = 0
    if profile == "history_one_turn" then
        operation_count = 1
    elseif profile == "functional" then
        operation_count = 2
    elseif profile == "operations" then
        operation_count = 3
    end

    -- The empty and instructions profiles perform no operation: they only
    -- measure creation cost.
    if operation_count == 0 then
        return {
            successes = 0,
            failures = 0,
            rejections = 0,
            completed = 0,
            elapsed = 0.0,
            ops_per_second = 0.0,
            p50_ms = 0.0,
            p95_ms = 0.0,
            p99_ms = 0.0,
            latency_count = 0
        }
    end

    for batch_start = 1, #ids, batch_size do
        local batch_end = math.min(batch_start + batch_size - 1, #ids)
        for offset = batch_start, batch_end do
            local id = ids[offset]
            local resident_index = id -- id equals creation index

            for op = 1, operation_count do
                local op_started = now_seconds()
                local ok, result = pcall(do_history_turn, runtime, id,
                    resident_index + op)
                local op_elapsed = now_seconds() - op_started
                latencies[#latencies + 1] = op_elapsed

                if ok then
                    successes = successes + 1
                    completed = completed + 1
                else
                    local message = tostring(result)
                    if message:find("AGENT_BUSY") or message:find("queue")
                        or message:find("Maximum") then
                        rejections = rejections + 1
                    else
                        failures = failures + 1
                    end
                end
            end
        end
    end

    local operation_elapsed = now_seconds() - operation_started
    table.sort(latencies)

    return {
        successes = successes,
        failures = failures,
        rejections = rejections,
        completed = completed,
        elapsed = operation_elapsed,
        ops_per_second = (operation_elapsed > 0)
            and (completed / operation_elapsed) or 0,
        p50_ms = percentile(latencies, 50) * 1000.0,
        p95_ms = percentile(latencies, 95) * 1000.0,
        p99_ms = percentile(latencies, 99) * 1000.0,
        latency_count = #latencies
    }
end

----------------------------------------------------------------------
-- State isolation validation
----------------------------------------------------------------------
local function validate_state_isolation(runtime, ids, profile, sample_size)
    local validation_started = now_seconds()
    local checked = 0
    local mismatches = 0

    local count = #ids
    local sample = {}
    if sample_size > 0 and count > 0 then
        -- Deterministic sample: first, last, and evenly spaced indices.
        local step = math.max(1, math.floor(count / sample_size))
        for index = 1, count, step do
            sample[#sample + 1] = index
            if #sample >= sample_size then
                break
            end
        end
    end

    for _, index in ipairs(sample) do
        local id = ids[index]
        local aitheron = runtime.aitherons and runtime.aitherons.aitherons[id]
        if not aitheron then
            mismatches = mismatches + 1
        else
            checked = checked + 1
            local expected_name = string.format("resident-%d", index)
            if aitheron.name ~= expected_name then
                mismatches = mismatches + 1
            end
            if profile == "instructions" or profile == "functional"
                or profile == "operations" then
                local expected_instructions =
                    string.format(INSTRUCTION_TEMPLATE, index)
                if aitheron.instructions ~= expected_instructions then
                    mismatches = mismatches + 1
                end
            end
            local expected_history_messages = 0
            if profile == "history_one_turn" then
                expected_history_messages = 2 -- one completed turn
            elseif profile == "functional" then
                expected_history_messages = 4 -- two completed turns
            elseif profile == "operations" then
                expected_history_messages = 6 -- three completed turns
            end
            if #aitheron.history ~= expected_history_messages then
                mismatches = mismatches + 1
            end
        end
    end

    local validation_elapsed = now_seconds() - validation_started
    return {
        checked = checked,
        mismatches = mismatches,
        elapsed = validation_elapsed
    }
end

----------------------------------------------------------------------
-- Destroy phase
----------------------------------------------------------------------
local function destroy_residents(runtime, ids, batch_size)
    local destroy_started = now_seconds()
    local successes = 0
    local failures = 0

    for batch_start = 1, #ids, batch_size do
        local batch_end = math.min(batch_start + batch_size - 1, #ids)
        for offset = batch_start, batch_end do
            local id = ids[offset]
            local ok, error_message = pcall(
                runtime.destroy_aitheron, runtime, id)
            if ok then
                successes = successes + 1
            else
                failures = failures + 1
            end
        end
    end

    local destroy_elapsed = now_seconds() - destroy_started
    return {
        successes = successes,
        failures = failures,
        elapsed = destroy_elapsed,
        ops_per_second = (destroy_elapsed > 0)
            and (successes / destroy_elapsed) or 0
    }
end

----------------------------------------------------------------------
-- ABI-equivalent overhead test (Lua direct path)
-- Creates and destroys a single resident to measure the base cost of
-- create+destroy without batching. Used as a baseline to compare against
-- the C Shim's abi_overhead phase (which includes the C->Lua ABI crossing).
----------------------------------------------------------------------
local function abi_overhead_test(runtime, with_instructions)
    local config = {
        name = "abi-overhead-resident"
    }
    if with_instructions then
        config.instructions = string.format(INSTRUCTION_TEMPLATE, 1)
    end
    local started = now_seconds()
    local ok, id_or_error = pcall(runtime.create_aitheron, runtime, config)
    local create_ok = ok
    local id = ok and id_or_error or nil
    if ok then
        local ok2, err2 = pcall(runtime.destroy_aitheron, runtime, id)
        if not ok2 then
            -- destroy failed, but create succeeded; still count the round trip
        end
    end
    local elapsed = now_seconds() - started
    return {
        ok = create_ok,
        elapsed = elapsed,
        ops_per_second = (elapsed > 0) and (1.0 / elapsed) or 0
    }
end

----------------------------------------------------------------------
-- Phase measurement wrapper
----------------------------------------------------------------------
local function heap_kib()
    return collectgarbage("count")
end

local function run_gc_and_time()
    collectgarbage("stop")
    collectgarbage("collect")
    local started = now_seconds()
    collectgarbage("collect")
    local elapsed = now_seconds() - started
    collectgarbage("restart")
    return elapsed
end

----------------------------------------------------------------------
-- Main
----------------------------------------------------------------------
local config = parse_arguments(arg)

if config.lua_path then
    package.path = config.lua_path .. ";" .. package.path
end

local runtime = make_runtime(config.scale)
runtime:start()

local rows = {}

local function record_row(phase, metrics, extras)
    local row = {
        phase = phase,
        scale = config.scale,
        profile = config.profile,
        path = "lua",
        count = metrics.count or 0,
        elapsed_seconds = metrics.elapsed or 0,
        ops_per_second = metrics.ops_per_second or 0,
        heap_kib_before = metrics.heap_before or 0,
        heap_kib_after = metrics.heap_after or 0,
        heap_delta_kib = metrics.heap_delta or 0,
        gc_seconds = metrics.gc_seconds or 0,
        p50_ms = metrics.p50_ms or 0,
        p95_ms = metrics.p95_ms or 0,
        p99_ms = metrics.p99_ms or 0,
        success_count = metrics.successes or 0,
        failed_count = metrics.failures or 0,
        rejected_count = metrics.rejections or 0,
        completed_count = metrics.completed or 0
    }
    if extras then
        for key, value in pairs(extras) do
            row[key] = value
        end
    end
    rows[#rows + 1] = row
end

-- Phase: abi_overhead (Lua direct baseline)
-- Creates and destroys a single resident to measure the base cost of
-- create+destroy without batching. Baseline to compare against the C Shim's
-- abi_overhead phase (which includes the C->Lua ABI crossing).
local abi_overhead_metrics = abi_overhead_test(runtime,
    config.profile == "instructions"
    or config.profile == "functional"
    or config.profile == "operations")
record_row("abi_overhead", {
    count = 1,
    elapsed = abi_overhead_metrics.elapsed,
    ops_per_second = abi_overhead_metrics.ops_per_second,
    heap_before = 0,
    heap_after = 0,
    heap_delta = 0,
    gc_seconds = 0,
    successes = abi_overhead_metrics.ok and 1 or 0,
    failures = abi_overhead_metrics.ok and 0 or 1,
    rejections = 0
})

-- Phase: creation
local heap_before_create = heap_kib()
local ids, create_metrics = create_residents(
    runtime, config.scale, config.profile, config.batch_size)
local heap_after_create = heap_kib()
local create_gc = run_gc_and_time()
record_row("create", {
    count = #ids,
    elapsed = create_metrics.elapsed,
    ops_per_second = create_metrics.ops_per_second,
    heap_before = heap_before_create,
    heap_after = heap_after_create,
    heap_delta = heap_after_create - heap_before_create,
    gc_seconds = create_gc,
    successes = create_metrics.successes,
    failures = create_metrics.failures,
    rejections = create_metrics.rejections
})

-- Phase: operation (history turns / second operation)
local heap_before_op = heap_kib()
local op_metrics = operation_phase(runtime, ids, config.profile,
    config.batch_size)
local heap_after_op = heap_kib()
local op_gc = run_gc_and_time()
record_row("operation", {
    count = #ids,
    elapsed = op_metrics.elapsed,
    ops_per_second = op_metrics.ops_per_second,
    heap_before = heap_before_op,
    heap_after = heap_after_op,
    heap_delta = heap_after_op - heap_before_op,
    gc_seconds = op_gc,
    successes = op_metrics.successes,
    failures = op_metrics.failures,
    rejections = op_metrics.rejections,
    completed = op_metrics.completed,
    p50_ms = op_metrics.p50_ms,
    p95_ms = op_metrics.p95_ms,
    p99_ms = op_metrics.p99_ms,
    latency_count = op_metrics.latency_count
})

-- Phase: state isolation validation
local heap_before_validate = heap_kib()
local validation = validate_state_isolation(runtime, ids, config.profile,
    config.validate_sample)
local heap_after_validate = heap_kib()
record_row("validate", {
    count = validation.checked,
    elapsed = validation.elapsed,
    ops_per_second = (validation.elapsed > 0)
        and (validation.checked / validation.elapsed) or 0,
    heap_before = heap_before_validate,
    heap_after = heap_after_validate,
    heap_delta = heap_after_validate - heap_before_validate,
    successes = validation.checked,
    failures = validation.mismatches
})

-- Phase: destroy
local heap_before_destroy = heap_kib()
local destroy_metrics = destroy_residents(runtime, ids, config.batch_size)
local heap_after_destroy = heap_kib()
local destroy_gc = run_gc_and_time()
record_row("destroy", {
    count = #ids,
    elapsed = destroy_metrics.elapsed,
    ops_per_second = destroy_metrics.ops_per_second,
    heap_before = heap_before_destroy,
    heap_after = heap_after_destroy,
    heap_delta = heap_after_destroy - heap_before_destroy,
    gc_seconds = destroy_gc,
    successes = destroy_metrics.successes,
    failures = destroy_metrics.failures
})

-- Phase: cleanup (post-destroy GC)
collectgarbage("stop")
collectgarbage("collect")
local heap_after_cleanup = heap_kib()
local cleanup_started = now_seconds()
collectgarbage("collect")
local cleanup_elapsed = now_seconds() - cleanup_started
collectgarbage("restart")
record_row("cleanup", {
    count = 0,
    elapsed = cleanup_elapsed,
    ops_per_second = 0,
    heap_before = heap_after_destroy,
    heap_after = heap_after_cleanup,
    heap_delta = heap_after_cleanup - heap_after_destroy,
    gc_seconds = cleanup_elapsed
})

runtime:stop()
runtime = nil
ids = nil
collectgarbage("collect")

----------------------------------------------------------------------
-- Output
----------------------------------------------------------------------
if config.output == "json" then
    local JSON = require("aither.codecs.json")
    local result = {
        config = {
            scale = config.scale,
            profile = config.profile,
            path = "lua",
            batch_size = config.batch_size,
            validate_sample = config.validate_sample
        },
        rows = rows
    }
    print(JSON.encode(result))
else
    print("# Resident Aitheron capacity benchmark -- direct Lua path")
    print("# scale=" .. config.scale .. " profile=" .. config.profile
        .. " batch_size=" .. config.batch_size)
    local fields = {
        "phase", "scale", "profile", "path", "count", "elapsed_seconds",
        "ops_per_second", "heap_kib_before", "heap_kib_after",
        "heap_delta_kib", "gc_seconds", "p50_ms", "p95_ms", "p99_ms",
        "success_count", "failed_count", "rejected_count", "completed_count"
    }
    print(table.concat(fields, ","))
    for _, row in ipairs(rows) do
        local values = {}
        for _, field in ipairs(fields) do
            values[#values + 1] = tostring(row[field] or 0)
        end
        print(table.concat(values, ","))
    end
end
