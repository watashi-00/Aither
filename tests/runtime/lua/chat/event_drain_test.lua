package.path = "src/?.lua;src/?/init.lua;" .. package.path

local EventDrain = require("aither.core.events.event_drain")

local passed = 0
local failed = 0

local function assert(condition, message)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. tostring(message))
    end
end

local function assert_error(fn, message)
    local ok, err = pcall(fn)
    if not ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: expected error but none was raised: " .. tostring(message))
    end
end

-- Test 1: New drain is empty
do
    local drain = EventDrain.new({ max_events = 10 })
    assert(drain:size() == 0, "new drain is empty")
end

-- Test 2: Push and poll
do
    local drain = EventDrain.new({ max_events = 10 })
    drain:push({ type = "test", id = "1" })
    assert(drain:size() == 1, "size is 1 after push")
    local events, dropped = drain:poll()
    assert(#events == 1, "poll returns 1 event")
    assert(events[1].type == "test", "event type preserved")
    assert(dropped == 0, "no dropped events")
    assert(drain:size() == 0, "drain is empty after poll")
end

-- Test 3: Bounded overflow drops oldest
do
    local drain = EventDrain.new({ max_events = 3 })
    drain:push({ id = "1" })
    drain:push({ id = "2" })
    drain:push({ id = "3" })
    assert(drain:size() == 3, "buffer full at 3")
    drain:push({ id = "4" })
    assert(drain:size() == 3, "size stays at max after overflow")
    local events, dropped = drain:poll()
    assert(#events == 3, "3 events remain after overflow")
    assert(dropped == 1, "1 event was dropped")
    assert(events[1].id == "2", "oldest (id=1) was dropped")
    assert(events[2].id == "3", "id=2 is first remaining")
    assert(events[3].id == "4", "id=4 is last")
end

-- Test 4: Callback is invoked on push
do
    local drain = EventDrain.new({ max_events = 10 })
    local received = nil
    drain:use_event(function(event) received = event end)
    drain:push({ type = "cb_test", id = "cb1" })
    assert(received ~= nil, "callback was invoked")
    assert(received.type == "cb_test", "callback received correct event")
    assert(received.id == "cb1", "callback received correct id")
end

-- Test 5: Multiple callbacks
do
    local drain = EventDrain.new({ max_events = 10 })
    local count1 = 0
    local count2 = 0
    drain:use_event(function() count1 = count1 + 1 end)
    drain:use_event(function() count2 = count2 + 1 end)
    drain:push({ type = "multi" })
    drain:push({ type = "multi" })
    assert(count1 == 2, "callback1 invoked twice")
    assert(count2 == 2, "callback2 invoked twice")
end

-- Test 6: Callback failure does not break push
do
    local drain = EventDrain.new({ max_events = 10 })
    local calls = 0
    drain:use_event(function() error("cb boom") end)
    drain:use_event(function() calls = calls + 1 end)
    -- Should not error even though first callback fails
    drain:push({ type = "resilient" })
    assert(calls == 1, "second callback still invoked after first fails")
end

-- Test 7: max_events validation
do
    assert_error(function()
        EventDrain.new({ max_events = 0 })
    end, "max_events=0 is invalid")
    assert_error(function()
        EventDrain.new({ max_events = -5 })
    end, "negative max_events is invalid")
end

-- Test 8: use_event validation
do
    local drain = EventDrain.new({ max_events = 10 })
    assert_error(function()
        drain:use_event("not a function")
    end, "use_event requires a function")
end

-- Test 9: callback error records are bounded
do
    local drain = EventDrain.new({ max_events = 4 })
    local calls = 0
    drain:use_event(function()
        calls = calls + 1
        error("cb " .. calls)
    end)
    for _ = 1, 200 do
        drain:push({ type = "bounded" })
    end
    assert(#drain.callback_errors == 128, "callback errors are capped")
    assert(drain.callback_errors[128]:find("cb 200", 1, true), "newest is kept")
end

print(string.format("Results: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
