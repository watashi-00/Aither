local Config = require("aither.core.config")
local ProviderCatalog = require("aither.providers.catalog")
local ProviderFactory = require("aither.providers.factory")

--- Provider registration, resolution and cleanup for the Runtime.
local Providers = {}

local PROVIDER_CAPABILITIES = {
    chat = "chat_provider",
    embedding = "embedding_provider",
    vector_store = "vector_store",
    session_store = "session_store"
}
Providers.CAPABILITY_ORDER = {
    "chat",
    "embedding",
    "vector_store",
    "session_store"
}

function Providers.close_storage(provider, closed_providers)
    if type(provider) ~= "table"
        or type(provider.close) ~= "function"
        or closed_providers[provider] then
        return nil
    end
    closed_providers[provider] = true
    local ok, result, close_error = pcall(provider.close, provider)
    if not ok then
        return tostring(result)
    end
    if result == false or (result == nil and close_error ~= nil) then
        return tostring(close_error or "provider close returned false")
    end
    return nil
end

function Providers.register_builtins(registries)
    for name, capabilities in pairs(ProviderCatalog) do
        for capability, module_path in pairs(capabilities) do
            local registered_module = module_path
            registries[capability]:register(name, {
                new = function(options)
                    return require(registered_module).new(options)
                end
            })
        end
    end
end

function Providers.configuration(self, capability)
    local configured = self.config.provider_configs[capability]
    if configured ~= nil then
        return configured
    end
    if capability ~= "chat" or type(self.config.chat_provider) ~= "string" then
        return nil
    end

    local config = {}
    for key, value in pairs(self.config.chat or {}) do
        config[key] = value
    end
    config.provider = self.config.chat_provider
    return config
end

function Providers.resolve(self, capability, defer_unknown)
    local spec = self.provider_specs[capability]
    if not spec then
        return true
    end

    local registry = self.provider_registries[capability]
    for _, candidate in ipairs(ProviderFactory.specs(spec)) do
        if not candidate.module and not registry:has(candidate.name) then
            if defer_unknown then
                if capability == "chat" then
                    self.config.chat_provider = spec.name
                end
                return false
            end
            error(
                "Unsupported " .. capability .. " provider: " .. candidate.name,
                2
            )
        end
    end

    local field = PROVIDER_CAPABILITIES[capability]
    local provider = ProviderFactory.instantiate(
        spec,
        function(candidate)
            return candidate.module or registry:get(candidate.name)
        end,
        capability
    )
    self.config[field] = provider
    local config_valid, config_error = Config.validate(self.config)
    if not config_valid then
        self.config[field] = nil
        Providers.close_storage(provider, {})
        error("Invalid Aither Configuration: " .. config_error, 2)
    end
    self.provider_specs[capability] = nil
    return true
end

function Providers.validate_chat(self)
    if type(self.config.chat_provider) == "table"
        and self.config.chat_provider.supports_tools == false
        and self.config.tools
        and self.config.tools.allow
        and #self.config.tools.allow > 0 then
        error(
            "Invalid Aither Configuration: chat_provider does not support enabled tools",
            2
        )
    end
end

return Providers
