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
--- instead. The worker transport itself also carries that predicate, so
--- call options that only carry `_aither_transport` (scheduled
--- executions and standalone service calls are built that way) still
--- observe cancellation: backoff sleeps are sliced and probe the
--- predicate between slices instead of running to the end of the delay
--- on the owner thread.
local Cancellation = {}

local SLICE_MS = 10

--- The cancellation predicate carried by call options, either directly
--- or on the worker/service transport in `_aither_transport`.
---@param options table?
---@return function?
function Cancellation.predicate(options)
    if type(options) ~= "table" then
        return nil
    end
    if type(options._aither_is_cancelled) == "function" then
        return options._aither_is_cancelled
    end
    local transport = options._aither_transport
    if type(transport) == "table"
        and type(transport.is_cancelled) == "function" then
        return transport.is_cancelled
    end
    return nil
end

--- Fill the reserved predicate option from the transport when the
--- caller only attached the transport, so a custom provider or store
--- receives the documented `_aither_is_cancelled` option instead of
--- having to know about the transport shape.
---@param options table
---@return table options
function Cancellation.with_predicate(options)
    if type(options) == "table"
        and options._aither_is_cancelled == nil then
        options._aither_is_cancelled = Cancellation.predicate(options)
    end
    return options
end

---@param options table?
---@return boolean
function Cancellation.is_cancelled(options)
    if type(options) ~= "table" then
        return false
    end
    local predicate = Cancellation.predicate(options)
    if predicate and predicate() == true then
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

--- Monotonic clock for deadline boundaries: the transport clock when
--- the call carries one, otherwise the native transport clock. Returns
--- nil only in a host with no native transport loaded, where no
--- monotonic source exists to measure against.
---@param options table?
---@return integer?
function Cancellation.now_ms(options)
    local transport = type(options) == "table"
        and options._aither_transport or nil
    if type(transport) == "table"
        and type(transport.monotonic_ms) == "function" then
        return transport.monotonic_ms()
    end
    local ok, native = pcall(require, "aither.transport.native")
    if ok and type(native.monotonic_ms) == "function" then
        return native.monotonic_ms()
    end
    return nil
end

---@param provider string
---@param fields table?
---@return table error
function Cancellation.timeout_error(provider, fields)
    local value = {
        provider = provider,
        message = provider .. " request exceeded its total_timeout",
        retryable = true
    }
    for key, field in pairs(fields or {}) do
        value[key] = field
    end
    return Errors.new("timeout", value)
end

--- Boundary check for code the Runtime cannot interrupt mid-step (a
--- custom provider, store, or host handler that ignores its options):
--- cancellation that landed during the call discards the result, and a
--- result that only arrives after the total timeout is an explicit
--- timeout instead of a silent late success.
---@param options table?
---@param provider string
---@param started_ms integer? From Cancellation.now_ms before the call.
---@param fields table?
function Cancellation.check_boundary(options, provider, started_ms, fields)
    Cancellation.check(options, provider, fields)
    local total_timeout = type(options) == "table"
        and (options.total_timeout or options.timeout) or nil
    if started_ms == nil or type(total_timeout) ~= "number"
        or total_timeout <= 0 then
        return
    end
    local now_ms = Cancellation.now_ms(options)
    if now_ms ~= nil and now_ms - started_ms >= total_timeout * 1000 then
        error(Cancellation.timeout_error(provider, fields), 0)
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

--- Sleep through `sleep_ms`, checking cancellation between slices so
--- a cancel during retry backoff or simulated latency stops the call
--- promptly. The source may be a native token, the predicate option,
--- or the worker/service transport predicate. Without any source this
--- is one plain sleep, exactly as before.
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
            and Cancellation.predicate(options) == nil) then
        sleep_ms(milliseconds)
        return
    end
    local transport = options._aither_transport
    local yield_sleep = type(transport) == "table"
        and transport.yields_on_sleep == true
        and coroutine.isyieldable()
    local remaining_ms = milliseconds
    while remaining_ms > 0 do
        Cancellation.check(options, provider)
        local slice_ms = math.min(SLICE_MS, remaining_ms)
        if yield_sleep then
            -- The owner loop resumes this coroutine at the slice
            -- deadline or as soon as cancellation is processed;
            -- blocking here would keep that loop from ever running.
            coroutine.yield("sleep", slice_ms)
        else
            sleep_ms(slice_ms)
        end
        remaining_ms = remaining_ms - slice_ms
    end
    Cancellation.check(options, provider)
end

return Cancellation
