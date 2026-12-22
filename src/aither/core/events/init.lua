---@class aither.core.events
--
-- Bounded lifecycle and operation event drain for the Aither Runtime.
-- Events are transport-independent and carry no sensitive content by default.

local EventDrain = require("aither.core.events.event_drain")

local Events = {}
Events.EventDrain = EventDrain

return Events
