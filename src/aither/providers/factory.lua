local CATALOG = require("aither.providers.catalog")
local ProviderContracts = require("aither.providers.contracts")
local Resilience = require("aither.providers.commons.resilience")
local Validation = require("aither.utils.validation")

local ProviderFactory = {}

local function resolve_custom_module(config, capability)
    if config.module_path == nil then
        return nil
    end
    if CATALOG[config.provider]
        and CATALOG[config.provider][capability] ~= nil then
        error("module_path cannot be used with a built-in provider", 3)
    end
    if not Validation.is_non_empty_string(config.module_path) then
        error(capability .. " provider module_path must be a non-empty string", 3)
    end

    local module_chunk, load_error = loadfile(config.module_path)
    if not module_chunk then
        error(
            "Unable to load custom " .. capability .. " provider module '"
                .. config.module_path .. "': " .. load_error,
            3
        )
    end

    local provider_module = module_chunk()
    if type(provider_module) ~= "table"
        or type(provider_module.new) ~= "function" then
        error(
            "Custom " .. capability .. " provider module must return a table with a new function",
            3
        )
    end
    return provider_module
end

local function provider_options(config, capability)
    local options = {}
    for key, value in pairs(config) do
        if key ~= "provider"
            and key ~= "module_path"
            and key ~= "write_policy"
            and key ~= "outbox"
            and key ~= "record"
            and key ~= "resilience"
            and key ~= "fallbacks"
            and not (
                key == "timeout"
                and (capability == "chat" or capability == "embedding")
            ) then
            options[key] = value
        end
    end
    return options
end

local function close_provider(provider)
    if type(provider) ~= "table" or type(provider.close) ~= "function" then
        return nil
    end
    local ok, result, close_error = pcall(provider.close, provider)
    if not ok then
        return tostring(result)
    end
    if result == false or (result == nil and close_error ~= nil) then
        return tostring(close_error or "provider close returned false")
    end
    return nil
end

local prepare_one

local function prepare_fallbacks(config, capability)
    if config.fallbacks == nil then
        return nil
    end
    if capability ~= "chat" and capability ~= "embedding" then
        error("fallbacks are only supported by chat and embedding providers", 2)
    end
    local is_dense, count = Validation.is_dense_array(config.fallbacks)
    if not is_dense or count == 0 or count > Resilience.MAX_FALLBACKS then
        error(
            capability .. " provider fallbacks must be a dense array of 1 to "
                .. Resilience.MAX_FALLBACKS .. " provider configurations",
            2
        )
    end
    local fallbacks = {}
    for index = 1, count do
        fallbacks[index] = prepare_one(config.fallbacks[index], capability, true)
    end
    return fallbacks
end

prepare_one = function(config, capability, is_fallback)
    if type(config) ~= "table" or not Validation.is_non_empty_string(config.provider) then
        error(capability .. " provider configuration requires a provider name", 2)
    end

    local write_policy = config.write_policy
    if write_policy == nil then
        write_policy = "fail_fast"
    end
    if capability ~= "session_store" and capability ~= "vector_store" then
        if config.write_policy ~= nil or config.outbox ~= nil then
            error("write_policy and outbox are only supported by persistence providers", 2)
        end
    elseif write_policy ~= "fail_fast" and write_policy ~= "outbox" then
        error(capability .. " write_policy must be 'fail_fast' or 'outbox'", 2)
    elseif write_policy == "outbox" and type(config.outbox) ~= "table" then
        error(capability .. " outbox configuration must be a table when write_policy is 'outbox'", 2)
    elseif write_policy == "fail_fast" and config.outbox ~= nil then
        error(capability .. " outbox configuration requires write_policy = 'outbox'", 2)
    end

    if config.record ~= nil then
        if capability ~= "chat" then
            error("record is only supported by chat providers", 2)
        end
        if is_fallback then
            error("record is only supported on the primary chat provider", 2)
        end
        if type(config.record) ~= "table" then
            error("chat provider record configuration must be a table", 2)
        end
        if not Validation.is_non_empty_string(config.record.path) then
            error("chat provider record.path must be a non-empty string", 2)
        end
    end

    if is_fallback and config.fallbacks ~= nil then
        error("fallback provider configurations cannot declare nested fallbacks", 2)
    end
    if config.resilience ~= nil
        and capability ~= "chat"
        and capability ~= "embedding" then
        error("resilience is only supported by chat and embedding providers", 2)
    end

    local timeout = nil
    if capability == "chat" or capability == "embedding" then
        timeout = config.timeout
        if timeout ~= nil
            and not Validation.is_finite_positive_number(timeout) then
            error(
                capability .. " provider timeout must be a finite positive number",
                2
            )
        end
    end

    return {
        name = config.provider,
        options = provider_options(config, capability),
        module = resolve_custom_module(config, capability),
        write_policy = write_policy,
        outbox = config.outbox,
        record = config.record,
        timeout = timeout,
        resilience = Resilience.validate(config.resilience, capability),
        fallbacks = prepare_fallbacks(config, capability)
    }
end

function ProviderFactory.prepare(config, capability)
    if config == nil then
        return nil
    end
    return prepare_one(config, capability, false)
end

--- Primary and fallback specs in configured order.
function ProviderFactory.specs(spec)
    local specs = { spec }
    for _, fallback in ipairs(spec.fallbacks or {}) do
        specs[#specs + 1] = fallback
    end
    return specs
end

local function instantiate_one(spec, entry, capability, created)
    local provider_module = spec.module or entry
    if type(provider_module) ~= "table"
        or type(provider_module.new) ~= "function" then
        error("provider_factory_invalid_entry: provider '"
            .. spec.name .. "' must expose new", 2)
    end

    local provider = provider_module.new(spec.options)
    created[#created + 1] = provider
    -- Stamp the configured provider name so observability events report
    -- the provider identity instead of guessing it from the model.
    if type(provider) == "table" and provider.provider_name == nil then
        provider.provider_name = spec.name
    end
    local valid, contract_error = ProviderContracts.validate(capability, provider)
    if not valid then
        local message = "Provider factory '" .. spec.name .. "' returned an invalid "
            .. capability .. " instance: " .. contract_error
        error(message, 2)
    end
    return provider
end

--- Instantiate a prepared provider spec.
--- `entry_or_resolver` is either the primary provider module entry or a
--- function resolving each primary/fallback spec to its registry entry.
function ProviderFactory.instantiate(spec, entry_or_resolver, capability)
    local resolver
    if type(entry_or_resolver) == "function" then
        resolver = entry_or_resolver
    else
        resolver = function(candidate)
            if candidate == spec then
                return entry_or_resolver
            end
            return nil
        end
    end

    local created = {}
    local ok, provider_or_error = pcall(function()
        local entries = {}
        for index, candidate in ipairs(ProviderFactory.specs(spec)) do
            local provider = instantiate_one(
                candidate,
                resolver(candidate),
                capability,
                created
            )
            entries[index] = {
                name = candidate.name,
                provider = provider,
                timeout = candidate.timeout,
                resilience = candidate.resilience
            }
        end

        local provider = entries[1].provider
        if spec.resilience ~= nil
            or spec.fallbacks ~= nil
            or spec.timeout ~= nil then
            provider = Resilience.wrap(entries, capability)
            local valid, contract_error =
                ProviderContracts.validate(capability, provider)
            if not valid then
                error(
                    "Provider factory '" .. spec.name
                        .. "' resilience wrapper returned an invalid "
                        .. capability .. " instance: " .. contract_error,
                    2
                )
            end
        end

        if spec.record ~= nil then
            local Recorder = require("aither.testing.recorder")
            local recorded = Recorder.new(provider, {
                path = spec.record.path,
                redact_strings = spec.record.redact_strings,
                provider_name = spec.name
            })
            local recorded_valid, recorded_error =
                ProviderContracts.validate(capability, recorded)
            if not recorded_valid then
                error(
                    "Provider factory '" .. spec.name
                        .. "' recording wrapper returned an invalid "
                        .. capability .. " instance: " .. recorded_error,
                    2
                )
            end
            return recorded
        end
        if spec.write_policy ~= "outbox" then
            return provider
        end

        local kind = capability == "session_store" and "session" or "vector"
        local wrapped_ok, wrapped = pcall(function()
            return require("aither.providers.commons.outbox_store").new(
                kind,
                provider,
                spec.outbox
            )
        end)
        if not wrapped_ok then
            error(tostring(wrapped), 0)
        end
        local wrapped_valid, wrapped_error =
            ProviderContracts.validate(capability, wrapped)
        if not wrapped_valid then
            local close_target = type(wrapped) == "table"
                and type(wrapped.close) == "function" and wrapped or provider
            local close_error = close_provider(close_target)
            local message = "Persistence outbox returned an invalid " .. capability
                .. " instance: " .. wrapped_error
            if close_error then
                message = message .. "; close failed: " .. close_error
            end
            error(message, 2)
        end
        return wrapped
    end)
    if not ok then
        local close_errors = {}
        local closed = {}
        for index = #created, 1, -1 do
            local provider = created[index]
            if not closed[provider] then
                closed[provider] = true
                local close_error = close_provider(provider)
                if close_error then
                    close_errors[#close_errors + 1] = close_error
                end
            end
        end
        local message = tostring(provider_or_error)
        if #close_errors > 0 then
            message = message .. "; provider close failed: "
                .. table.concat(close_errors, "; ")
        end
        error(message, 2)
    end
    return provider_or_error
end

return ProviderFactory
