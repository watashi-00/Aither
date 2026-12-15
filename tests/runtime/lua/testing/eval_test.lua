local Eval = require("aither.testing.eval")
local HostBootstrap = require("aither.host.bootstrap")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
    return err
end

local function fake_runtime(script, tools)
    local runtime = HostBootstrap({
        timeout = 5,
        tools = tools and { allow = { "get_time" } } or nil,
        chat = { provider = "fake", script = script }
    })
    if tools then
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
    end
    return runtime
end

-- Passing cases across every property kind.
do
    local report = Eval.run({
        {
            name = "greets",
            input = "Say hello",
            expect = {
                contains = { "hello", "there" },
                not_contains = "goodbye",
                matches = "^hello",
                finish_reason = "stop",
                tool_not_called = "get_time"
            }
        },
        {
            name = "exact answer",
            input = "Answer exactly",
            expect = { equals = "hello there" }
        },
        {
            name = "structured answer",
            input = "Answer as JSON",
            expect = {
                schema = {
                    type = "object",
                    properties = { answer = { type = "string" } },
                    required = { "answer" }
                }
            }
        },
        {
            name = "expected failure",
            input = "Fail please",
            expect = { error_contains = "scripted failure" }
        }
    }, {
        create_runtime = function(case)
            if case.name == "structured answer" then
                return fake_runtime({ { content = '{"answer":"hi"}' } })
            end
            if case.name == "expected failure" then
                return fake_runtime({ { error = "scripted failure" } })
            end
            return fake_runtime({ { content = "hello there" } })
        end
    })
    assert(report.ok)
    assert(report.total == 4 and report.passed == 4 and report.failed == 0)
    assert(Eval.assert(report) == report)
    local formatted = Eval.format(report)
    assert(formatted:find("eval: 4/4 cases passed", 1, true))
    assert(formatted:find("PASS greets", 1, true))
end

-- Tool properties observe the agent loop.
do
    local report = Eval.run({
        {
            name = "uses the clock",
            input = "What time is it?",
            expect = {
                tool_called = "get_time",
                contains = "12:00"
            }
        }
    }, {
        create_runtime = function()
            return fake_runtime({
                {
                    content = "",
                    tool_calls = {
                        { name = "get_time", arguments = { zone = "UTC" } }
                    }
                },
                { content = "It is 12:00 UTC" }
            }, true)
        end
    })
    assert(report.ok, Eval.format(report))
end

-- Failures name the case and the property that failed.
do
    local report = Eval.run({
        {
            name = "wrong greeting",
            input = "Say hello",
            expect = {
                contains = "goodbye",
                tool_called = "get_time",
                schema = { type = "object" }
            }
        },
        {
            name = "unexpected success",
            input = "Fail please",
            expect = { error_contains = "boom" }
        },
        {
            name = "unexpected failure",
            input = "Say hello",
            expect = { contains = "hello" }
        }
    }, {
        create_runtime = function(case)
            if case.name == "unexpected failure" then
                return fake_runtime({ { error = "provider down" } })
            end
            return fake_runtime({ { content = "hello there" } })
        end
    })
    assert(not report.ok)
    assert(report.passed == 0 and report.failed == 3)

    local first = report.cases[1]
    assert(first.name == "wrong greeting")
    local properties = {}
    for _, failure in ipairs(first.failures) do
        properties[failure.property] = failure.message
    end
    assert(properties.contains:find("goodbye", 1, true))
    assert(properties.tool_called:find("get_time", 1, true))
    assert(properties.schema ~= nil)

    local formatted = Eval.format(report)
    assert(formatted:find("eval: 0/3 cases passed", 1, true))
    assert(formatted:find("FAIL wrong greeting", 1, true))
    assert(formatted:find("contains:", 1, true))
    assert(formatted:find("tool_called:", 1, true))
    assert(formatted:find("error_contains:", 1, true))
    assert(formatted:find("error: chat failed: provider down", 1, true))

    local err = assert_error(function()
        Eval.assert(report)
    end, "FAIL wrong greeting")
    assert(tostring(err):find("contains:", 1, true))
end

-- A shared started Runtime can serve every case.
do
    local runtime = fake_runtime({
        { content = "one" },
        { content = "two" }
    })
    runtime:start()
    local report = Eval.run({
        { name = "first", input = "a", expect = { equals = "one" } },
        { name = "second", input = "b", expect = { equals = "two" } }
    }, { runtime = runtime })
    runtime:stop()
    assert(report.ok, Eval.format(report))
end

-- Custom checks receive the full result.
do
    local report = Eval.run({
        {
            name = "custom",
            input = "hi",
            expect = {
                check = function(result)
                    if result.response.usage.total_tokens > 0 then
                        return true
                    end
                    return false, "usage missing"
                end
            }
        }
    }, {
        create_runtime = function()
            return fake_runtime({ { content = "hi" } })
        end
    })
    assert(report.ok, Eval.format(report))
end

-- Harness misuse is explicit.
do
    assert_error(function()
        Eval.run({}, { runtime = {} })
    end, "non-empty dense array")
    assert_error(function()
        Eval.run({
            { name = "x", input = "hi", expect = { contains = "hi" } }
        }, {})
    end, "exactly one of options.runtime or options.create_runtime")
    assert_error(function()
        Eval.run({
            { name = "x", input = "hi", expect = { bogus = true } }
        }, { runtime = {} })
    end, "unsupported property 'bogus'")
    assert_error(function()
        Eval.run({
            { name = "dup", input = "hi", expect = { contains = "hi" } },
            { name = "dup", input = "hi", expect = { contains = "hi" } }
        }, {
            create_runtime = function()
                return fake_runtime({ { content = "hi" } })
            end
        })
    end, "duplicate eval case name 'dup'")
end

print("Eval harness tests passed")
