local JSON = require("aither.codecs.json")

local Hooks = {}

local HOOK_INTERVAL = 1000
local MAX_HOOK_ERRORS = 128

local function copy_value(value, copies)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end
    copies = copies or {}
    if copies[value] then
        return copies[value]
    end
    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[copy_value(key, copies)] = copy_value(item, copies)
    end
    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end
    return copy
end

local function invoke_limited(runtime, callback, data, context)
    if type(debug) ~= "table" or type(debug.sethook) ~= "function" then
        return false, "debug.sethook is unavailable"
    end
    local instructions = 0
    local thread = coroutine.create(function()
        return callback(copy_value(data), copy_value(context))
    end)
    debug.sethook(thread, function()
        instructions = instructions + HOOK_INTERVAL
        if instructions > runtime.config.limits.max_instructions_per_call then
            error("limit_exceeded: instructions", 0)
        end
    end, "", HOOK_INTERVAL)
    local ok, result = coroutine.resume(thread)
    debug.sethook(thread)
    if ok and coroutine.status(thread) ~= "dead" then
        return false, "hook yielded"
    end
    return ok, result
end

local function is_abort_result(result)
    if type(result) ~= "table" or result.abort == nil then
        return false
    end
    local count = 0
    for _ in pairs(result) do
        count = count + 1
    end
    return count == 1
end

function Hooks.copy(value)
    return copy_value(value)
end

function Hooks.before(runtime, point, data)
    local current = copy_value(data)
    for _, callback in ipairs(runtime.hooks[point] or {}) do
        local ok, result = invoke_limited(runtime, callback, current)
        if not ok then
            error("hook_failed: " .. point, 3)
        end
        if is_abort_result(result) then
            if type(result.abort) ~= "string" or result.abort == "" then
                error("hook_failed: " .. point, 3)
            end
            error("hook_aborted: " .. result.abort, 3)
        end
        if result ~= nil then
            current = copy_value(result)
        end
    end
    return current
end

function Hooks.before_tool(runtime, arguments, name)
    local current = copy_value(arguments)
    for _, callback in ipairs(runtime.hooks.before_tool or {}) do
        local ok, result = invoke_limited(runtime, callback, current, {
            name = name
        })
        if not ok then
            error("hook_failed: before_tool", 3)
        end
        if is_abort_result(result) then
            if type(result.abort) ~= "string" or result.abort == "" then
                error("hook_failed: before_tool", 3)
            end
            error("hook_aborted: " .. result.abort, 3)
        end
        if result ~= nil then
            current = copy_value(result)
        end
    end
    return current
end

function Hooks.after(runtime, point, data)
    for index, callback in ipairs(runtime.hooks[point] or {}) do
        local ok = invoke_limited(runtime, callback, data)
        if not ok then
            if #runtime.hook_error_records == MAX_HOOK_ERRORS then
                table.remove(runtime.hook_error_records, 1)
            end
            runtime.hook_error_records[#runtime.hook_error_records + 1] = {
                point = point,
                index = index,
                error = "hook_failed"
            }
            if runtime.observability then
                runtime.observability:emit({
                    type = "hook",
                    operation = point,
                    provider = "runtime",
                    outcome = "error",
                    error_code = "hook_failed"
                })
            else
                runtime.events:push({
                    type = "hook",
                    operation = point,
                    provider = "runtime",
                    outcome = "error",
                    error_code = "hook_failed"
                })
            end
        end
    end
end

function Hooks.errors(runtime)
    return copy_value(runtime.hook_error_records)
end

return Hooks
