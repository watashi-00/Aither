local CATALOG = require("aither.providers.catalog")
local Validation = require("aither.utils.validation")

local ProviderRegistry = {}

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
            and key ~= "outbox" then
            options[key] = value
        end
    end
    return options
end

function ProviderRegistry.prepare(config, capability)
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

    return {
        name = config.provider,
        options = provider_options(config),
        module = resolve_custom_module(config, capability),
        write_policy = write_policy,
        outbox = config.outbox
    }
end

function ProviderRegistry.instantiate(spec, entry, capability)
    local provider_module = spec.module or entry
    if type(provider_module) ~= "table"
        or type(provider_module.new) ~= "function" then
        error("registry_invalid_entry: provider '" .. spec.name .. "' must expose new", 2)
    end

    local store = provider_module.new(spec.options)
    if spec.write_policy ~= "outbox" then
        return store
    end

    local kind = capability == "session_store" and "session" or "vector"
    local ok, wrapped = pcall(function()
        return require("aither.providers.commons.outbox_store").new(
            kind,
            store,
            spec.outbox
        )
    end)
    if not ok then
        if type(store) == "table" and type(store.close) == "function" then
            pcall(store.close, store)
        end
        error(tostring(wrapped), 2)
    end
    return wrapped
end

return ProviderRegistry
