local Errors = require("aither.errors")

--- Internal cancellation-token checks for provider call options.
---
--- Host SDKs register a native cancellation token and pass its identifier
--- in the reserved `_aither_cancel_token` call option. The native
--- transport interrupts socket operations for that token directly; this
--- helper covers the stretches where no socket operation is in flight
--- (retry backoff, simulated fake-provider latency) so a cancelled call
--- stops instead of starting another attempt. Worker-pool executions
--- carry no token: their cancellation is owned by the Runtime scheduler
--- and the native pool, and a backoff sleep on the owner thread is not
--- interrupted by this helper.
local Cancellation = {}

local SLICE_MS = 10

---@param options table?
---@return boolean
function Cancellation.is_cancelled(options)
    if type(options) ~= "table" then
        return false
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
---@return table error
function Cancellation.error(provider)
    return Errors.new("cancelled", {
        provider = provider,
        message = provider .. " request was cancelled",
        -- Cancellation is a caller decision; retrying or falling back
        -- after it spends money the caller just refused to spend.
        retryable = false
    })
end

--- Raise the structured cancelled error when the call was cancelled.
---@param options table?
---@param provider string
function Cancellation.check(options, provider)
    if Cancellation.is_cancelled(options) then
        error(Cancellation.error(provider), 0)
    end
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
        or options._aither_cancel_token == nil then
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
