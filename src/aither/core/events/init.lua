---@class aither.core.events
--
-- Bounded lifecycle and operation event drain for the Aither Runtime.
-- Events are transport-independent and carry no sensitive content by default.

local EventDrain = require("aither.core.events.event_drain")

local Events = {}
Events.EventDrain = EventDrain

--- Create a provider operation event.
---@param id string correlation / execution id
---@param operation string "chat" | "embedding" | "vector_search" | ...
---@param provider string provider name
---@param model string model identifier
---@param duration_ms number
---@param outcome "success"|"error"|"timeout"|"cancelled"
---@param opts table? { error_code?, attempt? }
---@return table
function Events.provider_event(id, operation, provider, model, duration_ms, outcome, opts)
    opts = opts or {}
    return {
        type = "provider",
        id = id,
        operation = operation,
        provider = provider,
        model = model,
        duration_ms = duration_ms,
        outcome = outcome,
        error_code = opts.error_code,
        attempt = opts.attempt,
        timestamp = opts.timestamp,
        trace_id = opts.trace_id,
        span_id = opts.span_id,
        parent_span_id = opts.parent_span_id,
        aitheron_id = opts.aitheron_id,
        step = opts.step,
        tool_name = opts.tool_name,
        usage = opts.usage,
        cost = opts.cost,
    }
end

--- Create a tool operation event.
---@param id string tool call id
---@param operation string "tool_call"
---@param provider string "runtime" (tool execution happens in the Runtime)
---@param model string?
---@param duration_ms number
---@param outcome "success"|"error"|"timeout"|"cancelled"
---@param opts table? { error_code?, tool_name?, attempt? }
---@return table
function Events.tool_event(id, operation, provider, model, duration_ms, outcome, opts)
    opts = opts or {}
    return {
        type = "tool",
        id = id,
        operation = operation,
        provider = provider or "runtime",
        model = model,
        duration_ms = duration_ms,
        outcome = outcome,
        error_code = opts.error_code,
        attempt = opts.attempt,
        timestamp = opts.timestamp,
        trace_id = opts.trace_id,
        span_id = opts.span_id,
        parent_span_id = opts.parent_span_id,
        aitheron_id = opts.aitheron_id,
        step = opts.step,
        tool_name = opts.tool_name,
        usage = opts.usage,
        cost = opts.cost,
    }
end

--- Create a lifecycle event.
---@param id string
---@param operation string "start" | "stop" | "drain" | "cancel" | "event_callback"
---@param outcome "success"|"error"|"timeout"|"cancelled"
---@param opts table? { error_code? }
---@return table
function Events.lifecycle_event(id, operation, outcome, opts)
    opts = opts or {}
    return {
        type = "lifecycle",
        id = id,
        operation = operation,
        provider = nil,
        model = nil,
        duration_ms = nil,
        outcome = outcome,
        error_code = opts.error_code,
        attempt = nil,
        timestamp = opts.timestamp,
        trace_id = opts.trace_id,
        span_id = opts.span_id,
        parent_span_id = opts.parent_span_id,
        aitheron_id = opts.aitheron_id,
        step = opts.step,
        tool_name = opts.tool_name,
        usage = opts.usage,
        cost = opts.cost,
    }
end

--- Create a retry event.
---@param id string correlation / execution id
---@param operation string "chat" | "embedding" | ...
---@param provider string
---@param model string
---@param attempt number current attempt number
---@param delay_ms number delay before this attempt
---@param outcome "success"|"error"|"timeout"|"cancelled"
---@param opts table? { error_code? }
---@return table
function Events.retry_event(id, operation, provider, model, attempt, delay_ms, outcome, opts)
    opts = opts or {}
    return {
        type = "retry",
        id = id,
        operation = operation,
        provider = provider,
        model = model,
        duration_ms = delay_ms,
        outcome = outcome,
        error_code = opts.error_code,
        attempt = attempt,
        timestamp = opts.timestamp,
        trace_id = opts.trace_id,
        span_id = opts.span_id,
        parent_span_id = opts.parent_span_id,
        aitheron_id = opts.aitheron_id,
        step = opts.step,
        tool_name = opts.tool_name,
        usage = opts.usage,
        cost = opts.cost,
    }
end

--- Create a persistence event.
---@param id string
---@param operation string "session_append" | "vector_upsert" | ...
---@param outcome "success"|"error"|"timeout"|"cancelled"
---@param opts table? { error_code?, store? }
---@return table
function Events.persistence_event(id, operation, outcome, opts)
    opts = opts or {}
    return {
        type = "persistence",
        id = id,
        operation = operation,
        provider = opts.store,
        model = nil,
        duration_ms = nil,
        outcome = outcome,
        error_code = opts.error_code,
        attempt = nil,
        timestamp = opts.timestamp,
        trace_id = opts.trace_id,
        span_id = opts.span_id,
        parent_span_id = opts.parent_span_id,
        aitheron_id = opts.aitheron_id,
        step = opts.step,
        tool_name = opts.tool_name,
        usage = opts.usage,
        cost = opts.cost,
    }
end

return Events
