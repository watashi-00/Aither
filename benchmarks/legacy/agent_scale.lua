local Aither = require("aither")

local DEFAULT_COUNTS = { 1000, 10000, 20000 }
local INSTRUCTION_BYTES = 256

local function parse_counts(arguments)
    if #arguments == 0 then
        return DEFAULT_COUNTS
    end

    local counts = {}
    for _, value in ipairs(arguments) do
        local count = tonumber(value)
        if not count or count % 1 ~= 0 or count <= 0 then
            error("Agent counts must be positive integers", 0)
        end
        counts[#counts + 1] = count
    end
    return counts
end

local function make_runtime(agent_count)
    return Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = agent_count,
        debug = false,
        timeout = 1,
        chat_provider = {
            chat = function()
                return {
                    message = {
                        role = "assistant",
                        content = "benchmark response"
                    },
                    model = "fake-benchmark-model"
                }
            end
        }
    })
end

local function run_scenario(label, agent_count, with_instructions, with_history)
    collectgarbage("collect")
    local runtime = make_runtime(agent_count)
    runtime:start()
    collectgarbage("collect")

    local baseline_kib = collectgarbage("count")
    local agent_ids = {}
    local create_started = os.clock()
    for index = 1, agent_count do
        local config = {
            name = string.format("agent-%d", index)
        }
        if with_instructions then
            config.instructions = string.format(
                "Instruction %d: %s",
                index,
                string.rep("x", INSTRUCTION_BYTES)
            )
        end
        agent_ids[index] = runtime:create_aitheron(config)
    end
    local create_seconds = os.clock() - create_started

    local history_seconds = 0
    if with_history then
        local history_started = os.clock()
        for index = 1, agent_count do
            runtime:aitheron_chat(agent_ids[index], {
                role = "user",
                content = string.format("question-%d", index)
            })
        end
        history_seconds = os.clock() - history_started
    end

    collectgarbage("collect")
    local retained_kib = collectgarbage("count") - baseline_kib
    local bytes_per_agent = retained_kib * 1024 / agent_count
    print(string.format(
        "%s,%d,%.6f,%.6f,%.3f,%.1f",
        label,
        agent_count,
        create_seconds,
        history_seconds,
        retained_kib,
        bytes_per_agent
    ))

    runtime:stop()
    runtime = nil
    agent_ids = nil
    collectgarbage("collect")
end

local counts = parse_counts(arg)
print("# Lua GC heap only; excludes native allocations and process RSS")
print("scenario,agents,create_seconds,history_seconds,retained_heap_kib,bytes_per_agent")

for _, count in ipairs(counts) do
    run_scenario("empty", count, false, false)
    run_scenario("instructions_256_x", count, true, false)
    run_scenario("history_one_turn", count, false, true)
end
