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
    local config_valid, config_error = Config.validate(self.config, true)
    if not config_valid then
        self.config[field] = nil
        Providers.close_storage(provider, {})
        error("Invalid Aither Configuration: " .. config_error, 2)
    end
    self.provider_specs[capability] = nil
    return true
end

--- Prepare the named chat provider declarations from the Runtime config.
--- Each declaration is either a provider configuration (prepared through
--- the same factory as the default chat provider, so resilience, ordered
--- fallbacks, custom modules, and record options behave identically) or
--- an already constructed instance supplied by a Lua host.
--- Returns specs and instances keyed by the declared name.
function Providers.prepare_named_chat(self)
    local specs = {}
    local instances = {}
    for name, declaration in pairs(self.config.chat_providers or {}) do
        if type(declaration.chat) == "function" then
            instances[name] = declaration
        else
            specs[name] = ProviderFactory.prepare(declaration, "chat")
        end
    end
    return specs, instances
end

--- Resolve prepared named chat providers into instances, in place.
--- Mirrors Providers.resolve: an unregistered provider type is deferred
--- while the Runtime is CREATED so the host can still register a custom
--- provider factory before start, and is an explicit error afterwards.
--- Returns true when every named provider is resolved.
function Providers.resolve_named_chat(self, defer_unknown)
    local registry = self.provider_registries.chat
    local names = {}
    for name in pairs(self.named_chat_provider_specs) do
        names[#names + 1] = name
    end
    table.sort(names)
    for _, name in ipairs(names) do
        local spec = self.named_chat_provider_specs[name]
        if spec then
            for _, candidate in ipairs(ProviderFactory.specs(spec)) do
                if not candidate.module and not registry:has(candidate.name) then
                    if defer_unknown then
                        return false
                    end
                    error(
                        "Unsupported chat provider: " .. candidate.name
                            .. " (named provider '" .. name .. "')",
                        2
                    )
                end
            end
            self.named_chat_providers[name] = ProviderFactory.instantiate(
                spec,
                function(candidate)
                    return candidate.module or registry:get(candidate.name)
                end,
                "chat"
            )
            self.named_chat_provider_specs[name] = nil
        end
    end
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

--- Instantiate a temporary VectorStore from a host configuration, for
--- embedding migration from an old table or collection. The caller owns
--- closing it. An outbox source is rejected: queued writes would make
--- the scan incomplete and a queued delete would not be confirmed.
function Providers.instantiate_vector_store(self, config)
    if type(config) ~= "table" then
        error("source VectorStore configuration must be a table", 2)
    end
    if config.write_policy == "outbox" then
        error("source VectorStore must not use write_policy = 'outbox'; "
            .. "drain the old store's outbox and pass its plain "
            .. "configuration", 2)
    end
    local spec = ProviderFactory.prepare(config, "vector_store")
    local registry = self.provider_registries.vector_store
    if not spec.module and not registry:has(spec.name) then
        error("Unsupported vector_store provider: " .. spec.name, 2)
    end
    return ProviderFactory.instantiate(
        spec,
        function(candidate)
            return candidate.module or registry:get(candidate.name)
        end,
        "vector_store"
    )
end

return Providers
