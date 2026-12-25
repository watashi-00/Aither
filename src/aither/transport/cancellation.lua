local Errors = require("aither.errors")

--- Internal cancellation checks for provider and VectorStore call
--- options.
---
--- Host SDKs register a native cancellation token and pass its identifier
--- in the reserved `_aither_cancel_token` call option. The native
--- transport interrupts socket operations for that token directly; this
--- helper covers the stretches where no socket operation is in flight
--- (retry backoff, simulated fake-provider latency, embedding batches,
--- VectorStore stages) so a cancelled call stops instead of starting
--- another attempt or stage. Worker-pool executions carry no token:
--- their cancellation is owned by the Runtime scheduler, the native
--- pool, or the standalone service client connection, and reaches this
--- helper through the reserved `_aither_is_cancelled` predicate option
--- instead. A backoff sleep on the owner thread is not interrupted by
--- the predicate form.
local Cancellation = {}

local SLICE_MS = 10

---@param options table?
---@return boolean
function Cancellation.is_cancelled(options)
    if type(options) ~= "table" then
        return false
    end
    if type(options._aither_is_cancelled) == "function"
        and options._aither_is_cancelled() == true then
        return true
    end
    local token_id = options._aither_cancel_token
    if token_id == nil then
        return false
    end
    local ok, native = pcall(require, "aither.transport.native")
    if not ok or type(native.cancel_token_cancelled) ~= "function" then
        -- A token was registered against a native build that cannot
        -- report its state. Returning false would silently sleep
        -- through the backoff and start another attempt, so fail
        -- explicitly like the HTTP transport without cancellation
        -- support.
        error(
            "The native transport does not support cancellation checks; "
                .. "rebuild the native transport to match the Runtime",
            2
        )
    end
    return native.cancel_token_cancelled(token_id) == true
end

---@param provider string
---@param fields table? Extra structured fields, such as the operation
--- and the partial progress a cancelled indexing call already persisted.
---@return table error
function Cancellation.error(provider, fields)
    local value = {
        provider = provider,
        message = provider .. " request was cancelled",
        -- Cancellation is a caller decision; retrying or falling back
        -- after it spends money the caller just refused to spend.
        retryable = false
    }
    for key, field in pairs(fields or {}) do
        value[key] = field
    end
    return Errors.new("cancelled", value)
end

--- Raise the structured cancelled error when the call was cancelled.
---@param options table?
---@param provider string
function Cancellation.check(options, provider, fields)
    if Cancellation.is_cancelled(options) then
        error(Cancellation.error(provider, fields), 0)
    end
end

--- Whether an operation context carries any cancellation source.
---@param context table?
---@return boolean
function Cancellation.has_source(context)
    return type(context) == "table"
        and (context.cancel_token ~= nil
            or type(context.is_cancelled) == "function")
end

--- The reserved call options for an operation context. Contexts are the
--- internal per-operation tables the Runtime threads through chat,
--- embedding, and retrieval; `cancel_token` is a registered native token
--- identifier and `is_cancelled` is the worker-pool or service predicate.
---@param context table?
---@return table
function Cancellation.options_from_context(context)
    if type(context) ~= "table" then
        return {}
    end
    return {
        _aither_cancel_token = context.cancel_token,
        _aither_is_cancelled = context.is_cancelled
    }
end

--- Raise the structured cancelled error when the context was cancelled.
---@param context table?
---@param provider string
function Cancellation.check_context(context, provider, fields)
    if Cancellation.has_source(context) then
        Cancellation.check(
            Cancellation.options_from_context(context), provider, fields)
    end
end

--- Copy call options without the reserved cancellation keys, for stores
--- that persist options (the durable outbox) where a token identifier is
--- meaningless after restart and a predicate cannot be serialized.
---@param options table?
---@return table?
function Cancellation.strip(options)
    if type(options) ~= "table" then
        return options
    end
    local stripped = {}
    for key, value in pairs(options) do
        if key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled"
            and key ~= "_aither_transport" then
            stripped[key] = value
        end
    end
    return stripped
end

--- Sleep through `sleep_ms`, checking the cancellation token between
--- slices so a cancel during retry backoff or simulated latency stops
--- the call promptly. Without a token this is one plain sleep, exactly
--- as before.
---@param options table?
---@param provider string
---@param milliseconds number
---@param sleep_ms fun(milliseconds: number)
function Cancellation.sleep(options, provider, milliseconds, sleep_ms)
    if milliseconds <= 0 then
        return
    end
    if type(options) ~= "table"
        or (options._aither_cancel_token == nil
            and type(options._aither_is_cancelled) ~= "function") then
        sleep_ms(milliseconds)
        return
    end
    local remaining_ms = milliseconds
    while remaining_ms > 0 do
        Cancellation.check(options, provider)
        local slice_ms = math.min(SLICE_MS, remaining_ms)
        sleep_ms(slice_ms)
        remaining_ms = remaining_ms - slice_ms
    end
    Cancellation.check(options, provider)
end

return Cancellation
