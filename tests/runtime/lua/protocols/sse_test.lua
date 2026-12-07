local SSE = require("aither.protocols.sse")

local function stream(lines)
    local index = 0
    return SSE.new(function()
        index = index + 1
        return lines[index]
    end)
end

local events = stream({
    ": keep-alive",
    "event: response.delta",
    "data: first",
    "data:second",
    "id: 7",
    "",
    "data: value:with:colons",
    "",
    "data:",
    "",
    nil
})

local first = events:next()
assert(first.type == "response.delta")
assert(first.data == "first\nsecond")
assert(first.id == "7")

local second = events:next()
assert(second.type == "message")
assert(second.data == "value:with:colons")
assert(second.id == "7")

local third = events:next()
assert(third.type == "message")
assert(third.data == "")
assert(third.id == "7")
assert(events:next() == nil)
assert(events:next() == nil)

local ignored = stream({
    "event: no-data",
    "unknown: ignored",
    "",
    "data: [DONE]",
    "",
    nil
})
local done = ignored:next()
assert(done.type == "message")
assert(done.data == "[DONE]")
assert(ignored:next() == nil)

local empty_event = stream({
    "event:",
    "data: empty event name",
    "",
    nil
}):next()
assert(empty_event.type == "message")

local incomplete = stream({
    "event: partial",
    "data: discarded",
    nil
})
assert(incomplete:next() == nil)

local invalid_reader = pcall(function()
    SSE.new({}):next()
end)
assert(not invalid_reader)

local invalid_line = pcall(function()
    SSE.new(function()
        return true
    end):next()
end)
assert(not invalid_line)

print("SSE parser tests passed")
