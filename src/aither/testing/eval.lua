local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")

--- Small property-based eval harness for Runtime configurations.
---
--- Each case sends one chat turn and checks deterministic properties of the
--- outcome — no model-graded judging, so a report is reproducible in CI
--- against the fake provider or a recorded conversation, and equally usable
--- against a live provider when evaluating a prompt or model change:
---
---     local Eval = require("aither.testing.eval")
---     local report = Eval.run({
---         {
---             name = "greets the user",
---             input = "Say hello",
---             expect = { contains = "hello" }
---         },
---         {
---             name = "uses the clock tool",
---             input = "What time is it?",
---             expect = { tool_called = "get_time", contains = "12:00" }
---         }
---     }, {
---         create_runtime = function()
---             return build_runtime_with_fake_provider()
---         end
---     })
---     Eval.assert(report) -- raises, naming each failing case and property
---
--- Supported properties (`expect`):
---
--- - `contains` / `not_contains`: substring, or array of substrings, matched
---   against the final assistant content.
--- - `equals`: exact final content.
--- - `matches`: Lua pattern the final content must match.
--- - `finish_reason`: exact finish reason.
--- - `tool_called` / `tool_not_called`: tool name, or array of names,
---   matched against the turn's tool events and any tool calls left in the
---   final response.
--- - `schema`: JSON Schema table; the final content must be JSON matching
---   it (same validator as structured output).
--- - `error_contains`: the turn must fail with an error containing the
---   substring. Without it, any error fails the case.
--- - `check`: `function(result)` returning `true`, or `false, message`
---   (Lua hosts only; `result` carries response, content, tool events, and
---   error).
local Eval = {}

local PROPERTY_NAMES = {
    contains = true,
    not_contains = true,
    equals = true,
    matches = true,
    finish_reason = true,
    tool_called = true,
    tool_not_called = true,
    schema = true,
    error_contains = true,
    check = true
}

local function as_array(value)
    if type(value) == "table" then
        return value
    end
    return { value }
end

local function validate_case(case, index)
    local label = "eval case " .. index
    if type(case) ~= "table" then
        error(label .. " must be a table", 3)
    end
    if not Validation.is_non_empty_string(case.name) then
        error(label .. " must carry a non-empty name", 3)
    end
    label = "eval case '" .. case.name .. "'"
    if case.input == nil and case.messages == nil then
        error(label .. " must carry input or messages", 3)
    end
    if case.input ~= nil and type(case.input) ~= "string" then
        error(label .. " input must be a string", 3)
    end
    if case.messages ~= nil and type(case.messages) ~= "table" then
        error(label .. " messages must be an array", 3)
    end
    if case.options ~= nil and type(case.options) ~= "table" then
        error(label .. " options must be a table", 3)
    end
    if type(case.expect) ~= "table" then
        error(label .. " must carry an expect table", 3)
    end
    for key in pairs(case.expect) do
        if not PROPERTY_NAMES[key] then
            error(
                label .. " uses unsupported property '" .. tostring(key) .. "'",
                3
            )
        end
    end
    if case.expect.check ~= nil and type(case.expect.check) ~= "function" then
        error(label .. " expect.check must be a function", 3)
    end
    for _, name in ipairs({
        "contains", "not_contains", "tool_called", "tool_not_called"
    }) do
        local value = case.expect[name]
        if value ~= nil then
            for _, entry in ipairs(as_array(value)) do
                if type(entry) ~= "string" then
                    error(
                        label .. " expect." .. name
                            .. " must be a string or an array of strings",
                        3
                    )
                end
            end
        end
    end
    for _, name in ipairs({
        "equals", "matches", "finish_reason", "error_contains"
    }) do
        if case.expect[name] ~= nil
            and type(case.expect[name]) ~= "string" then
            error(label .. " expect." .. name .. " must be a string", 3)
        end
    end
    if case.expect.schema ~= nil then
        local valid, message = Schema.validate(case.expect.schema)
        if not valid then
            error(label .. " expect.schema: " .. message, 3)
        end
    end
end

local function called_tool_names(result)
    local names = {}
    local seen = {}
    local function add(name)
        if type(name) == "string" and not seen[name] then
            seen[name] = true
            names[#names + 1] = name
        end
    end
    for _, event in ipairs(result.tool_events or {}) do
        if event.type == "tool_call_started" then
            add(event.name)
        end
    end
    local response = result.response
    if response and response.message and response.message.tool_calls then
        for _, call in ipairs(response.message.tool_calls) do
            add(call.name)
        end
    end
    return names, seen
end

local function check_case(case, result)
    local expect = case.expect
    local failures = {}
    local function fail(property, message)
        failures[#failures + 1] = {
            property = property,
            message = message
        }
    end

    if result.error ~= nil then
        if expect.error_contains ~= nil then
            if not tostring(result.error):find(expect.error_contains, 1, true) then
                fail(
                    "error_contains",
                    "error '" .. tostring(result.error)
                        .. "' does not contain '" .. expect.error_contains .. "'"
                )
            end
        else
            fail("error", "chat failed: " .. tostring(result.error))
        end
        -- Remaining properties describe a successful response; reporting
        -- them against a missing one would only add noise.
        if expect.check ~= nil then
            local ok, message = expect.check(result)
            if not ok then
                fail("check", tostring(message or "custom check failed"))
            end
        end
        return failures
    end

    if expect.error_contains ~= nil then
        fail(
            "error_contains",
            "expected an error containing '" .. expect.error_contains
                .. "' but the chat succeeded"
        )
    end

    local content = result.content or ""
    for _, needle in ipairs(as_array(expect.contains or {})) do
        if not content:find(needle, 1, true) then
            fail(
                "contains",
                "content does not contain '" .. needle .. "': " .. content
            )
        end
    end
    for _, needle in ipairs(as_array(expect.not_contains or {})) do
        if content:find(needle, 1, true) then
            fail(
                "not_contains",
                "content must not contain '" .. needle .. "': " .. content
            )
        end
    end
    if expect.equals ~= nil and content ~= expect.equals then
        fail(
            "equals",
            "content '" .. content .. "' does not equal '"
                .. expect.equals .. "'"
        )
    end
    if expect.matches ~= nil and not content:match(expect.matches) then
        fail(
            "matches",
            "content '" .. content .. "' does not match pattern '"
                .. expect.matches .. "'"
        )
    end
    if expect.finish_reason ~= nil
        and result.response.finish_reason ~= expect.finish_reason then
        fail(
            "finish_reason",
            "finish_reason is '" .. tostring(result.response.finish_reason)
                .. "', expected '" .. expect.finish_reason .. "'"
        )
    end

    local _, called = called_tool_names(result)
    for _, name in ipairs(as_array(expect.tool_called or {})) do
        if not called[name] then
            fail("tool_called", "tool '" .. name .. "' was not called")
        end
    end
    for _, name in ipairs(as_array(expect.tool_not_called or {})) do
        if called[name] then
            fail("tool_not_called", "tool '" .. name .. "' was called")
        end
    end

    if expect.schema ~= nil then
        local ok, parsed = pcall(JSON.decode, content)
        if not ok then
            fail("schema", "content is not valid JSON: " .. content)
        else
            local matches, message = Schema.matches(parsed, expect.schema)
            if not matches then
                fail("schema", "content does not match schema: " .. message)
            end
        end
    end

    if expect.check ~= nil then
        local ok, message = expect.check(result)
        if not ok then
            fail("check", tostring(message or "custom check failed"))
        end
    end

    return failures
end

local function read_tool_events(runtime)
    if type(runtime.tool_events) ~= "function" then
        return {}
    end
    local events_ok, events = pcall(function()
        return runtime:tool_events()
    end)
    if events_ok and type(events) == "table" then
        return events
    end
    return {}
end

local function run_case(runtime, case)
    local messages = case.messages
        or { { role = "user", content = case.input } }
    -- tool_events() is the Runtime-wide log, so a reused Runtime
    -- carries earlier cases' events. Remember the last event seen
    -- before this case and keep only what was recorded after it; the
    -- marker is matched by identity because the bounded log drops its
    -- oldest entries and indexes shift.
    local before = read_tool_events(runtime)
    local marker = before[#before]
    local ok, response = pcall(function()
        return runtime:chat(messages, case.options)
    end)
    local result = {
        name = case.name,
        tool_events = {}
    }
    local after = read_tool_events(runtime)
    local first_new = 1
    if marker ~= nil then
        for index = #after, 1, -1 do
            if after[index] == marker then
                first_new = index + 1
                break
            end
        end
    end
    for index = first_new, #after do
        result.tool_events[#result.tool_events + 1] = after[index]
    end
    if ok then
        result.response = response
        -- Eval properties match user-visible text only; reasoning parts
        -- are never the content under test.
        result.content = response.message
            and Content.text_of(response.message.content) or ""
    else
        result.error = response
    end
    result.failures = check_case(case, result)
    result.ok = #result.failures == 0
    return result
end

---@class EvalOptions
---@field runtime table? Started Runtime reused for every case.
---@field create_runtime fun(case: table): table? Fresh Runtime per case;
---the harness starts it and stops it after the case. Preferred with the
---fake provider so each case gets its own script.

--- Run eval cases and return a report:
--- `{ total, passed, failed, ok, cases = { { name, ok, failures =
--- { { property, message } }, content?, error? } } }`.
---@param cases table[]
---@param options EvalOptions
---@return table
function Eval.run(cases, options)
    if type(cases) ~= "table" then
        error("Eval cases must be an array", 2)
    end
    local is_dense, count = Validation.is_dense_array(cases)
    if not is_dense or count == 0 then
        error("Eval cases must be a non-empty dense array", 2)
    end
    options = options or {}
    if type(options) ~= "table" then
        error("Eval options must be a table", 2)
    end
    if (options.runtime == nil) == (options.create_runtime == nil) then
        error(
            "Eval requires exactly one of options.runtime or options.create_runtime",
            2
        )
    end
    if options.create_runtime ~= nil
        and type(options.create_runtime) ~= "function" then
        error("Eval options.create_runtime must be a function", 2)
    end

    local report = {
        total = count,
        passed = 0,
        failed = 0,
        cases = {}
    }
    local seen_names = {}
    for index = 1, count do
        local case = cases[index]
        validate_case(case, index)
        if seen_names[case.name] then
            error("duplicate eval case name '" .. case.name .. "'", 2)
        end
        seen_names[case.name] = true

        local runtime = options.runtime
        local owned = false
        if options.create_runtime then
            runtime = options.create_runtime(case)
            owned = true
            if type(runtime) ~= "table"
                or type(runtime.chat) ~= "function" then
                error(
                    "Eval create_runtime must return a Runtime for case '"
                        .. case.name .. "'",
                    2
                )
            end
            if type(runtime.start) == "function" then
                runtime:start()
            end
        end

        local ok, result = pcall(run_case, runtime, case)
        if owned and type(runtime.stop) == "function" then
            pcall(function()
                runtime:stop()
            end)
        end
        if not ok then
            error(result, 0)
        end

        report.cases[index] = result
        if result.ok then
            report.passed = report.passed + 1
        else
            report.failed = report.failed + 1
        end
    end
    report.ok = report.failed == 0
    return report
end

--- Human-readable report naming every failing case and the property that
--- failed, suitable for CI logs.
---@param report table
---@return string
function Eval.format(report)
    local lines = {
        string.format(
            "eval: %d/%d cases passed",
            report.passed,
            report.total
        )
    }
    for _, case in ipairs(report.cases) do
        if case.ok then
            lines[#lines + 1] = "PASS " .. case.name
        else
            lines[#lines + 1] = "FAIL " .. case.name
            for _, failure in ipairs(case.failures) do
                lines[#lines + 1] = "  " .. failure.property
                    .. ": " .. failure.message
            end
        end
    end
    return table.concat(lines, "\n")
end

--- Raise with the formatted report when any case failed; return the report
--- otherwise. Intended for test suites and CI.
---@param report table
---@return table
function Eval.assert(report)
    if not report.ok then
        error(Eval.format(report), 2)
    end
    return report
end

return Eval
