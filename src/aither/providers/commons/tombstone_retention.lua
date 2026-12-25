local Validation = require("aither.utils.validation")

local TombstoneRetention = {}

-- Tombstones block a source migration rerun from resurrecting an ID
-- deleted only from the target. They cannot live forever, so every
-- built-in store keeps them for a bounded retention window (30 days by
-- default) and prunes the expired ones automatically on writes, plus
-- on demand through prune_tombstones. Pruning only ever removes
-- tombstones older than the window, so a rerun inside the window
-- still skips the ID. A tombstone recorded before timestamps existed
-- has no deleted_at; pruning backfills it with the current time
-- instead of dropping it, so upgrading never reopens a resurrection.
TombstoneRetention.DEFAULT_RETENTION_SECONDS = 30 * 24 * 60 * 60
-- Opportunistic pruning on writes is throttled to once per hour per
-- store instance; explicit prune_tombstones always runs.
TombstoneRetention.PRUNE_INTERVAL_SECONDS = 60 * 60

function TombstoneRetention.validate_retention(value, provider_name)
    if value == nil then
        return TombstoneRetention.DEFAULT_RETENTION_SECONDS
    end
    if not Validation.is_finite_positive_number(value) then
        error(provider_name
            .. " tombstone_retention_seconds must be a finite "
            .. "positive number", 3)
    end
    return value
end

-- Resolve one prune call: an explicit retention_seconds override may
-- be zero (prune every timestamped tombstone now, an operator
-- decision), and now_epoch_seconds pins the clock for tests and
-- backfill runs. Unknown options fail instead of being ignored.
function TombstoneRetention.resolve_prune_options(
    options, configured_retention, provider_name
)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error(provider_name .. " prune_tombstones options must be a table", 3)
    end
    for key in pairs(options) do
        if key ~= "retention_seconds" and key ~= "now_epoch_seconds"
            and key ~= "timeout" and key ~= "total_timeout"
            and key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled"
            and key ~= "_aither_transport" then
            error(provider_name
                .. " unsupported prune_tombstones option: "
                .. tostring(key), 3)
        end
    end
    local retention = options.retention_seconds
    if retention == nil then
        retention = configured_retention
    elseif not Validation.is_finite_number(retention) or retention < 0 then
        error(provider_name
            .. " prune_tombstones retention_seconds must be a finite "
            .. "non-negative number", 3)
    end
    local now = options.now_epoch_seconds
    if now == nil then
        now = os.time()
    elseif not Validation.is_finite_number(now) or now < 0 then
        error(provider_name
            .. " prune_tombstones now_epoch_seconds must be a finite "
            .. "non-negative number", 3)
    end
    return retention, now, now - retention,
        options.now_epoch_seconds ~= nil
end

return TombstoneRetention
