--- Bounded event drain for Runtime lifecycle and operation events.
--
-- Provides a transport-independent, bounded stream of events usable from Lua,
-- Java, and JavaScript hosts. Events carry stable execution correlation,
-- operation/provider/model, duration, and outcome where available. Sensitive
-- content (prompts, tool arguments, credentials) is never emitted by default.
--
-- The drain supports two consumption models:
--  * push: a callback registered via Runtime:use_event (frozen after start)
--  * pull: Runtime:poll_events() returns pending events since the last call
--
-- When the bounded buffer overflows, the oldest events are dropped (drop-oldest
-- policy). A counter of dropped events is tracked and reported in the next
-- drained batch so hosts can detect gaps. The buffer is a ring, so pushing
-- into a full drain stays O(1) at the maximum configured capacity.
local EventDrain = {}
EventDrain.__index = EventDrain

local MAX_CALLBACK_ERRORS = 128
local MAX_CALLBACKS = 64

---@class EventDrainConfig
---@field max_events integer? Maximum buffered events; defaults to 1024.

---@param config EventDrainConfig?
---@return EventDrain
function EventDrain.new(config)
    config = config or {}
    local max_events = config.max_events or 1024
    if type(max_events) ~= "number" or max_events < 1 then
        error("max_events must be a positive integer", 2)
    end
    local self = setmetatable({}, EventDrain)
    self.max_events = math.floor(max_events)
    self.buffer = {}
    self.head = 1
    self.count = 0
    self.dropped = 0
    self.dropped_total = 0
    self.callbacks = {}
    self.callback_error_count = 0
    return self
end

local function copy_event(value, copies)
    if type(value) ~= "table" then
        return value
    end
    copies = copies or {}
    if copies[value] then
        return copies[value]
    end
    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[key] = copy_event(item, copies)
    end
    return copy
end

--- Push an event into the drain. If a callback is registered, it is invoked
-- synchronously with a copy, so a callback cannot mutate the buffered
-- event another consumer will poll. If the buffer is full, the oldest
-- event is dropped. Callback failures are recorded under a hard cap and
-- never propagate to the producer.
---@param event table
function EventDrain:push(event)
    if self.count >= self.max_events then
        self.buffer[self.head] = event
        self.head = self.head % self.max_events + 1
        self.dropped = self.dropped + 1
        self.dropped_total = self.dropped_total + 1
    else
        local index = (self.head + self.count - 1) % self.max_events + 1
        self.buffer[index] = event
        self.count = self.count + 1
    end

    for _, cb in ipairs(self.callbacks) do
        local ok, err = pcall(cb, copy_event(event))
        if not ok then
            -- Callback failures are recorded in a non-recursive field so a
            -- failing callback cannot cause unbounded recursion.
            self.callback_error_count = self.callback_error_count + 1
            self.callback_errors = self.callback_errors or {}
            if #self.callback_errors == MAX_CALLBACK_ERRORS then
                table.remove(self.callback_errors, 1)
            end
            self.callback_errors[#self.callback_errors + 1] = tostring(err)
        end
    end
end

--- Register a callback for events. Frozen after start (like hooks). The
--- number of callbacks is capped so registration cannot grow without bound.
---@param callback function
function EventDrain:use_event(callback)
    if type(callback) ~= "function" then
        error("Event callback must be a function", 2)
    end
    if #self.callbacks >= MAX_CALLBACKS then
        error("event callback limit exceeded: at most "
            .. MAX_CALLBACKS .. " callbacks", 2)
    end
    self.callbacks[#self.callbacks + 1] = callback
end

--- Drain all pending events in emission order. Returns a list of events
--- and the number dropped since the last drain.
---@return table events, integer dropped
function EventDrain:poll()
    local events = {}
    for offset = 0, self.count - 1 do
        local index = (self.head + offset - 1) % self.max_events + 1
        events[offset + 1] = self.buffer[index]
    end
    self.buffer = {}
    self.count = 0
    self.head = 1
    local dropped = self.dropped
    self.dropped = 0
    return events, dropped
end

--- Return the number of buffered events.
---@return integer
function EventDrain:size()
    return self.count
end

return EventDrain
