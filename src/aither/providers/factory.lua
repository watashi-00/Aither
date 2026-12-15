local CATALOG = require("aither.providers.catalog")
local ProviderContracts = require("aither.providers.contracts")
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

local function provider_options(config)
    local options = {}
    for key, value in pairs(config) do
        if key ~= "provider"
            and key ~= "module_path"
            and key ~= "write_policy"
            and key ~= "outbox"
            and key ~= "record" then
            options[key] = value
        end
    end
    return options
end

local function close_invalid_store(provider)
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

function ProviderFactory.prepare(config, capability)
    if config == nil then
        return nil
    end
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
        if type(config.record) ~= "table" then
            error("chat provider record configuration must be a table", 2)
        end
        if not Validation.is_non_empty_string(config.record.path) then
            error("chat provider record.path must be a non-empty string", 2)
        end
    end

    return {
        name = config.provider,
        options = provider_options(config),
        module = resolve_custom_module(config, capability),
        write_policy = write_policy,
        outbox = config.outbox,
        record = config.record
    }
end

function ProviderFactory.instantiate(spec, entry, capability)
    local provider_module = spec.module or entry
    if type(provider_module) ~= "table"
        or type(provider_module.new) ~= "function" then
        error("provider_factory_invalid_entry: provider '"
            .. spec.name .. "' must expose new", 2)
    end

    local provider = provider_module.new(spec.options)
    local valid, contract_error = ProviderContracts.validate(capability, provider)
    if not valid then
        local close_error
        if capability == "vector_store" or capability == "session_store" then
            close_error = close_invalid_store(provider)
        end
        local message = "Provider factory '" .. spec.name .. "' returned an invalid "
            .. capability .. " instance: " .. contract_error
        if close_error then
            message = message .. "; close failed: " .. close_error
        end
        error(
            message,
            2
        )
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
    local ok, wrapped = pcall(function()
        return require("aither.providers.commons.outbox_store").new(
            kind,
            provider,
            spec.outbox
        )
    end)
    if not ok then
        local close_error = close_invalid_store(provider)
        local message = tostring(wrapped)
        if close_error then
            message = message .. "; provider close failed: " .. close_error
        end
        error(message, 2)
    end
    local wrapped_valid, wrapped_error =
        ProviderContracts.validate(capability, wrapped)
    if not wrapped_valid then
        local close_target = type(wrapped) == "table"
            and type(wrapped.close) == "function" and wrapped or provider
        local close_error = close_invalid_store(close_target)
        local message = "Persistence outbox returned an invalid " .. capability
            .. " instance: " .. wrapped_error
        if close_error then
            message = message .. "; close failed: " .. close_error
        end
        error(
            message,
            2
        )
    end
    return wrapped
end

return ProviderFactory
