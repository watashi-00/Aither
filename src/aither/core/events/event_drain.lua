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
-- drained batch so hosts can detect gaps.
local EventDrain = {}
EventDrain.__index = EventDrain

local MAX_CALLBACK_ERRORS = 128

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
    self.max_events = max_events
    self.buffer = {}
    self.head = 1
    self.count = 0
    self.dropped = 0
    self.callbacks = {}
    return self
end

--- Push an event into the drain. If a callback is registered, it is invoked
-- synchronously. If the buffer is full, the oldest event is dropped.
---@param event table
function EventDrain:push(event)
    if self.count >= self.max_events then
        -- Drop oldest.
        table.remove(self.buffer, self.head)
        self.count = self.count - 1
        self.dropped = self.dropped + 1
    end
    self.buffer[#self.buffer + 1] = event
    self.count = self.count + 1

    for _, cb in ipairs(self.callbacks) do
        local ok, err = pcall(cb, event)
        if not ok then
            -- Callback failures are recorded in a non-recursive field so a
            -- failing callback cannot cause unbounded recursion.
            self.callback_errors = self.callback_errors or {}
            if #self.callback_errors == MAX_CALLBACK_ERRORS then
                table.remove(self.callback_errors, 1)
            end
            self.callback_errors[#self.callback_errors + 1] = tostring(err)
        end
    end
end

--- Register a callback for events. Frozen after start (like hooks).
---@param callback function
function EventDrain:use_event(callback)
    if type(callback) ~= "function" then
        error("Event callback must be a function", 2)
    end
    self.callbacks[#self.callbacks + 1] = callback
end

--- Drain all pending events. Returns a list of events and the number dropped
-- since the last drain.
---@return table events, integer dropped
function EventDrain:poll()
    local events = self.buffer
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
