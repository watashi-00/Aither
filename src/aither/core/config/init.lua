---@class Config: AitherConfig
local Config = {}
Config.__index = Config
local ProviderContracts = require("aither.providers.contracts")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")
local TokenCounter = require("aither.core.agents.token_counter")

local DEFAULT_MAX_MEMORY_BYTES = 64 * 1024 * 1024
local DEFAULT_MAX_INSTRUCTIONS_PER_CALL = 10000000
local DEFAULT_MAX_TOOL_STEPS = 8
local DEFAULT_MAX_TOOL_RESULT_BYTES = 65536
local MAX_SAFE_INTEGER = 9007199254740991

local function validate_limits(limits)
    if limits == nil then
        return true
    end
    if type(limits) ~= "table" then
        return false, "limits must be a table"
    end

    for key in pairs(limits) do
        if key ~= "max_memory_bytes" and key ~= "max_instructions_per_call" then
            return false, "limits contains an unsupported option: " .. tostring(key)
        end
    end
    for _, key in ipairs({ "max_memory_bytes", "max_instructions_per_call" }) do
        local value = limits[key]
        if value ~= nil
            and (not Validation.is_positive_integer(value)
                or value > MAX_SAFE_INTEGER) then
            return false, "limits." .. key .. " must be a positive safe integer"
        end
    end
    return true
end

local CONCURRENCY_KEYS = {
    max_in_flight = true,
    max_queued = true,
    max_pending_events = true,
    worker_count = true,
    provider_limits = true
}

local function validate_concurrency(config)
    if config == nil then
        return true
    end
    if type(config) ~= "table" then
        return false, "concurrency must be a table"
    end
    for key in pairs(config) do
        if not CONCURRENCY_KEYS[key] then
            return false, "concurrency contains an unsupported option: "
                .. tostring(key)
        end
    end
    if not Validation.is_positive_integer(config.max_in_flight) then
        return false, "concurrency.max_in_flight must be a positive integer"
    end
    if config.max_in_flight > 65536 then
        return false, "concurrency.max_in_flight must not exceed 65536"
    end
    if not Validation.is_non_negative_integer(config.max_queued) then
        return false, "concurrency.max_queued must be a non-negative integer"
    end
    if config.max_queued > 65536 - config.max_in_flight then
        return false, "concurrency.max_in_flight + max_queued must not exceed 65536"
    end
    if config.worker_count ~= nil
        and (not Validation.is_positive_integer(config.worker_count)
            or config.worker_count > 256
            or config.worker_count > config.max_in_flight) then
        return false, "concurrency.worker_count must be a positive integer no greater than 256 and max_in_flight"
    end
    if config.max_pending_events ~= nil
        and not Validation.is_positive_integer(config.max_pending_events) then
        return false, "concurrency.max_pending_events must be a positive integer"
    end
    if config.max_pending_events ~= nil and config.max_pending_events > 65536 then
        return false, "concurrency.max_pending_events must not exceed 65536"
    end
    if config.provider_limits ~= nil then
        if type(config.provider_limits) ~= "table" then
            return false, "concurrency.provider_limits must be a table"
        end
        for provider, limit in pairs(config.provider_limits) do
            if type(provider) ~= "string" or provider == "" then
                return false, "concurrency.provider_limits keys must be non-empty strings"
            end
            if not Validation.is_positive_integer(limit) then
                return false, "concurrency provider limits must be positive integers"
            end
        end
    end
    return true
end


local MAX_PRICE_MODELS = 128

local function validate_observability(config)
    local observability = config.observability
    if observability == nil then
        return true
    end
    if type(observability) ~= "table" then
        return false, "observability must be a table"
    end
    for key in pairs(observability) do
        if key ~= "enabled" and key ~= "include_payloads"
            and key ~= "max_events" and key ~= "prices" then
            return false, "observability contains an unsupported option: "
                .. tostring(key)
        end
    end
    for _, key in ipairs({ "enabled", "include_payloads" }) do
        if observability[key] ~= nil
            and type(observability[key]) ~= "boolean" then
            return false, "observability." .. key .. " must be a boolean"
        end
    end
    if observability.max_events ~= nil
        and (not Validation.is_positive_integer(observability.max_events)
            or observability.max_events > 65536) then
        return false, "observability.max_events must be a positive integer "
            .. "no greater than 65536"
    end
    local prices = observability.prices
    if prices == nil then
        return true
    end
    if type(prices) ~= "table" then
        return false, "observability.prices must be a table"
    end
    for key in pairs(prices) do
        if key ~= "currency" and key ~= "models" then
            return false, "observability.prices contains an unsupported "
                .. "option: " .. tostring(key)
        end
    end
    if not Validation.is_non_empty_string(prices.currency)
        or #prices.currency > 16 then
        return false, "observability.prices.currency must be a non-empty "
            .. "string of at most 16 bytes"
    end
    local is_dense, count = Validation.is_dense_array(prices.models)
    if not is_dense or count == 0 or count > MAX_PRICE_MODELS then
        return false, "observability.prices.models must be a dense array "
            .. "of 1 to " .. MAX_PRICE_MODELS .. " price entries"
    end
    local seen = {}
    for index = 1, count do
        local entry = prices.models[index]
        local label = "observability.prices.models[" .. index .. "]"
        if type(entry) ~= "table" then
            return false, label .. " must be a table"
        end
        for key in pairs(entry) do
            if key ~= "provider" and key ~= "model"
                and key ~= "prompt_per_million"
                and key ~= "completion_per_million" then
                return false, label .. " contains an unsupported option: "
                    .. tostring(key)
            end
        end
        if entry.provider ~= nil
            and (not Validation.is_non_empty_string(entry.provider)
                or #entry.provider > 128) then
            return false, label .. ".provider must be a non-empty string "
                .. "of at most 128 bytes"
        end
        if not Validation.is_non_empty_string(entry.model)
            or #entry.model > 256 then
            return false, label .. ".model must be a non-empty string "
                .. "of at most 256 bytes"
        end
        for _, key in ipairs({
            "prompt_per_million", "completion_per_million"
        }) do
            if not Validation.is_finite_number(entry[key])
                or entry[key] < 0 then
                return false, label .. "." .. key
                    .. " must be a finite non-negative number"
            end
        end
        local identity = (entry.provider or "") .. "\0" .. entry.model
        if seen[identity] then
            return false, label .. " duplicates an earlier price entry "
                .. "for the same provider and model"
        end
        seen[identity] = true
    end
    return true
end

-- Copy the validated observability configuration so later host mutation
-- of the original table cannot change Runtime behavior or pricing.
local function normalize_observability(observability)
    if observability == nil then
        return nil
    end
    local normalized = {
        enabled = observability.enabled,
        include_payloads = observability.include_payloads,
        max_events = observability.max_events
    }
    if observability.prices then
        local models = {}
        for index, entry in ipairs(observability.prices.models) do
            models[index] = {
                provider = entry.provider,
                model = entry.model,
                prompt_per_million = entry.prompt_per_million,
                completion_per_million = entry.completion_per_million
            }
        end
        normalized.prices = {
            currency = observability.prices.currency,
            models = models
        }
    end
    return normalized
end

---@param config AitherConfig
---@return Config
function Config.new(config)
    local valid, err = Config.validate(config)

    if not valid then
        error("Invalid Aither Configuration: " ..err, 2)
    end

    ---@type Config
    local self = setmetatable({}, Config)

    self.max_resident_aitherons = config.max_resident_aitherons
    self.max_aitheron_history_turns = config.max_aitheron_history_turns or 100
    self.aitherons_enabled = config.aitherons_enabled == true
    self.timeout    = config.timeout
    self.total_timeout = config.total_timeout or config.timeout
    self.embedding_provider = config.embedding_provider
    self.vector_store = config.vector_store
    self.session_store = config.session_store
    self.chat_provider = config.chat_provider
    self.chat_providers = config.chat_providers or {}
    self.chat = config.chat
    self.provider_configs = config.provider_configs or {}
    self.tools = config.tools
    self.concurrency = config.concurrency
    self.limits = {
        max_memory_bytes = config.limits and config.limits.max_memory_bytes
            or DEFAULT_MAX_MEMORY_BYTES,
        max_instructions_per_call = config.limits
            and config.limits.max_instructions_per_call
            or DEFAULT_MAX_INSTRUCTIONS_PER_CALL
    }
    self.max_tool_steps = config.max_tool_steps or DEFAULT_MAX_TOOL_STEPS
    self.max_tool_result_bytes = config.max_tool_result_bytes
        or DEFAULT_MAX_TOOL_RESULT_BYTES
    self.observability = normalize_observability(config.observability)
    self.token_counter = config.token_counter

    return self
end

local MAX_NAMED_CHAT_PROVIDERS = 64

-- A named chat provider declaration is either a provider configuration
-- table (the same shape as provider_configs.chat, resolved through the
-- provider factory, including resilience and fallbacks) or, for direct
-- Lua embedding, an already constructed chat provider instance.
local function validate_chat_providers(chat_providers)
    if chat_providers == nil then
        return true
    end
    if type(chat_providers) ~= "table" then
        return false, "chat_providers must be a table"
    end
    local count = 0
    for name, declaration in pairs(chat_providers) do
        count = count + 1
        if count > MAX_NAMED_CHAT_PROVIDERS then
            return false, "chat_providers must declare at most "
                .. MAX_NAMED_CHAT_PROVIDERS .. " providers"
        end
        if not Validation.is_non_empty_string(name) or #name > 64 then
            return false,
                "chat_providers names must be non-empty strings of at most 64 bytes"
        end
        if type(declaration) ~= "table" then
            return false, "chat_providers." .. name
                .. " must be a provider configuration or instance"
        end
        if type(declaration.chat) == "function" then
            local valid, contract_error =
                ProviderContracts.validate("chat", declaration)
            if not valid then
                return false, "chat_providers." .. name .. ": " .. contract_error
            end
        elseif not Validation.is_non_empty_string(declaration.provider) then
            return false, "chat_providers." .. name
                .. " must declare a provider name or expose a chat function"
        end
    end
    return true
end

-- Every top-level Runtime configuration key. Unknown keys are rejected
-- instead of silently dropped, so a typo cannot quietly discard the
-- declared limit, provider, or policy.
local CONFIG_KEYS = {
    max_resident_aitherons = true,
    max_aitheron_history_turns = true,
    aitherons_enabled = true,
    timeout = true,
    total_timeout = true,
    embedding_provider = true,
    vector_store = true,
    session_store = true,
    chat_provider = true,
    chat_providers = true,
    chat = true,
    provider_configs = true,
    tools = true,
    concurrency = true,
    limits = true,
    max_tool_steps = true,
    max_tool_result_bytes = true,
    observability = true,
    token_counter = true
}

---@param config AitherConfig
---@param internal boolean? True when revalidating a constructed Config
--- instance, whose keys were already checked at construction and which
--- carries internal fields (such as the observability tracker) that a
--- host configuration must not declare.
---@return boolean, string?
function Config.validate(config, internal)
    if type(config) ~= "table" then
        return false, "config must be a table"
    end
    if not internal then
        for key in pairs(config) do
            if not CONFIG_KEYS[key] then
                return false, tostring(key)
                    .. " is not a supported configuration option"
            end
        end
    end
    if config.provider_configs ~= nil then
        if type(config.provider_configs) ~= "table" then
            return false, "provider_configs must be a table"
        end
        for capability in pairs(config.provider_configs) do
            if capability ~= "chat"
                and capability ~= "embedding"
                and capability ~= "vector_store"
                and capability ~= "session_store" then
                return false, "provider_configs contains an unsupported capability: "
                    .. tostring(capability)
            end
        end
    end

    local chat_providers_valid, chat_providers_error =
        validate_chat_providers(config.chat_providers)
    if not chat_providers_valid then
        return false, chat_providers_error
    end

    if config.aitherons_enabled ~= nil and type(config.aitherons_enabled) ~= "boolean" then
        return false, "aitherons_enabled must be a boolean"
    end
    local max_resident_aitherons = config.max_resident_aitherons
    if max_resident_aitherons ~= nil
        and not Validation.is_positive_integer(max_resident_aitherons) then
        return false, "max_resident_aitherons must be a positive integer"
    end
    if config.max_aitheron_history_turns ~= nil
        and not Validation.is_positive_integer(config.max_aitheron_history_turns) then
        return false, "max_aitheron_history_turns must be a positive integer"
    end
    if config.token_counter ~= nil then
        local counter_valid, counter_error =
            TokenCounter.validate_spec(config.token_counter)
        if not counter_valid then
            return false, counter_error
        end
    end

    local limits_valid, limits_error = validate_limits(config.limits)
    if not limits_valid then
        return false, limits_error
    end

    if not Validation.is_finite_positive_number(config.timeout) then
        return false, "timeout must be a finite positive number"
    end

    if config.total_timeout ~= nil
        and not Validation.is_finite_positive_number(config.total_timeout) then
        return false, "total_timeout must be a finite positive number"
    end

    local concurrency_valid, concurrency_error = validate_concurrency(config.concurrency)
    if not concurrency_valid then
        return false, concurrency_error
    end

    if config.max_tool_steps ~= nil
        and (not Validation.is_positive_integer(config.max_tool_steps)
            or config.max_tool_steps > 65536) then
        return false, "max_tool_steps must be a positive integer no greater than 65536"
    end
    if config.max_tool_result_bytes ~= nil
        and (not Validation.is_positive_integer(config.max_tool_result_bytes)
            or config.max_tool_result_bytes > 16777216) then
        return false, "max_tool_result_bytes must be a positive integer no greater than 16777216"
    end

    local observability_valid, observability_error =
        validate_observability(config)
    if not observability_valid then
        return false, observability_error
    end

    if config.tools ~= nil then
        if type(config.tools) ~= "table" then
            return false, "tools must be a table"
        end
        for key in pairs(config.tools) do
            if key ~= "allow" and key ~= "host" then
                return false, "tools contains an unsupported option: "
                    .. tostring(key)
            end
        end
        if config.tools.allow ~= nil then
            if type(config.tools.allow) ~= "table" then
                return false, "tools.allow must be a list of tool names"
            end
            for index, name in ipairs(config.tools.allow) do
                if not Validation.is_non_empty_string(name)
                    or name ~= config.tools.allow[index] then
                    return false, "tools.allow must contain only non-empty strings"
                end
            end
            if rawlen(config.tools.allow) ~= #config.tools.allow then
                return false, "tools.allow must be a dense array"
            end
        end
        if config.tools.host ~= nil then
            local is_dense, count = Validation.is_dense_array(config.tools.host)
            if not is_dense then
                return false, "tools.host must be a dense array"
            end
            local seen_names = {}
            for index = 1, count do
                local tool = config.tools.host[index]
                if type(tool) ~= "table" then
                    return false, "tools.host[" .. index .. "] must be a table"
                end
                for key in pairs(tool) do
                    if key ~= "name"
                        and key ~= "description"
                        and key ~= "input_schema"
                        and key ~= "timeout_ms" then
                        return false, "tools.host[" .. index .. "] contains an unsupported option: "
                            .. tostring(key)
                    end
                end
                if not Validation.is_non_empty_string(tool.name) then
                    return false, "tools.host[" .. index .. "].name must be a non-empty string"
                end
                if seen_names[tool.name] then
                    return false, "tools.host contains duplicate name '" .. tool.name .. "'"
                end
                seen_names[tool.name] = true
                if tool.description ~= nil and type(tool.description) ~= "string" then
                    return false, "tools.host[" .. index .. "].description must be a string"
                end
                if tool.handler ~= nil then
                    return false, "tools.host descriptors cannot contain a handler"
                end
                if type(tool.input_schema) ~= "table"
                    or tool.input_schema.type ~= "object" then
                    return false, "tools.host[" .. index .. "].input_schema must have type = 'object'"
                end
                local schema_valid, schema_error = Schema.validate(tool.input_schema)
                if not schema_valid then
                    return false, "tools.host[" .. index .. "].input_schema: " .. schema_error
                end
                if tool.timeout_ms ~= nil
                    and (not Validation.is_positive_integer(tool.timeout_ms)
                        or tool.timeout_ms > 4294967295) then
                    return false, "tools.host[" .. index .. "].timeout_ms must be a positive 32-bit integer"
                end
            end
        end
    end

    local provider_fields = {
        embedding = "embedding_provider",
        vector_store = "vector_store",
        session_store = "session_store"
    }
    for _, capability in ipairs({
        "embedding",
        "vector_store",
        "session_store"
    }) do
        local provider = config[provider_fields[capability]]
        if provider ~= nil then
            local valid, contract_error =
                ProviderContracts.validate(capability, provider)
            if not valid then
                return false, contract_error
            end
        end
    end

    if type(config.chat_provider) == "string"
        and config.chat ~= nil
        and type(config.chat) ~= "table" then
        return false, "chat must be a table when chat_provider is a registered name"
    end
    if config.chat_provider ~= nil and type(config.chat_provider) ~= "string" then
        local valid, contract_error =
            ProviderContracts.validate("chat", config.chat_provider)
        if not valid then
            return false, contract_error
        end
    end

    return true
end

---@class AitherChatConfig
---@field chat_provider AitherChatModel?
---@field timeout number
---@field total_timeout number?

---@class AitherConfig : AitherChatConfig
---@field max_resident_aitherons integer?
---@field max_aitheron_history_turns integer? Defaults to 100 retained turns per Aitheron.
---@field aitherons_enabled boolean? Enables logical Aitheron management; disabled by default.
---@field token_counter AitherTokenCounterSpec? Default token counter for Aitheron context budgets.
---@field concurrency AitherConcurrencyOptions?
---@field limits AitherRuntimeLimits?
---@field max_tool_steps integer? Maximum tool executions per chat; defaults to 8, at most 65536.
---@field max_tool_result_bytes integer? Tool result truncation limit in bytes; defaults to 65536, at most 16777216.
---@field embedding_provider AitherEmbeddingModel?
---@field vector_store AitherVectorStore?
---@field session_store AitheronSessionStore?
---@field provider_configs table<string, table>?
---@field chat_providers table<string, AitherModelProviderConfig|AitherChatModel>? Named chat providers an Aitheron can select by name.
---@field tools AitherToolConfiguration?
---@field observability AitherObservabilityConfig?

---@class AitherToolConfiguration
---@field allow string[]? Names of registered tools that providers may call.
---@field host AitherHostToolDescriptor[]? Tool schemas whose handlers are supplied by the host SDK.

---@class AitherHostToolDescriptor
---@field name string
---@field description string?
---@field input_schema table JSON Schema object for tool arguments.
---@field timeout_ms integer? Maximum host-handler duration; defaults to 30000 milliseconds.

---@class AitherConcurrencyOptions
---@field max_in_flight integer
---@field max_queued integer
---@field max_pending_events integer?
---@field worker_count integer? Native I/O workers; the maximum number of concurrent provider streams. Defaults to min(16, max_in_flight), at most 256.
---@field provider_limits table<string, integer>?

---@class AitherRuntimeLimits
---@field max_memory_bytes integer? Defaults to 67108864 bytes per Lua state.
---@field max_instructions_per_call integer? Defaults to 10000000 instructions.

---@class AitherObservabilityConfig
---@field enabled boolean? Emit structured events and aggregate usage; defaults to true.
---@field include_payloads boolean? Include bounded prompt and tool payloads in events; defaults to false (redacted).
---@field max_events integer? Maximum buffered events; defaults to 1024, at most 65536.
---@field prices AitherPriceTable? Host-supplied prices for cost estimation; absent means no cost is reported.

---@class AitherPriceTable
---@field currency string Currency code the prices are denominated in.
---@field models AitherModelPrice[] At most 128 entries.

---@class AitherModelPrice
---@field provider string? Provider name this price applies to; absent matches any provider.
---@field model string Model name this price applies to.
---@field prompt_per_million number Price per million prompt tokens.
---@field completion_per_million number Price per million completion tokens.

---@alias AitherChatMessageRole "system"|"user"|"assistant"|"tool"

---@class AitherEmbeddingModel
---@field embed? fun(self: AitherEmbeddingModel, input: string, options?: table): AitherEmbeddingModelResponse
---@field embed_many? fun(self: AitherEmbeddingModel, inputs: string[], options?: table): AitherEmbeddingModelResponse[]
---@field supports_worker_transport? boolean
---@field embed_async? fun(self: AitherEmbeddingModel, input: string, options: table): AitherEmbeddingModelResponse
---@field embed_many_async? fun(self: AitherEmbeddingModel, inputs: string[], options: table): AitherEmbeddingModelResponse[]
---@field ready_async? fun(self: AitherEmbeddingModel, options: table): boolean

---@class AitherEmbeddingModelResponse
---@field vector number[]
---@field model string

---@class AitherDocument
---@field id string
---@field text string
---@field metadata table?

---@class AitherVectorStoreEntry
---@field document AitherDocument
---@field vector number[]
---@field model string Embedding model that generated the vector.
---@field dimensions integer Vector dimensionality.

---@class AitherVectorStoreOptions
---@field timeout number?
---@field total_timeout number?

---@class AitherChunkingOptions
---@field max_chars integer Maximum chunk size in bytes.
---@field overlap_chars integer? Bytes repeated from the previous chunk.

---@class AitherIndexOptions
---@field chunking AitherChunkingOptions? Split documents into chunks before embedding.
---@field embedding_batch_size integer? Maximum inputs per embedding/upsert batch.

---@class AitherVectorStoreSearchOptions : AitherVectorStoreOptions
---@field limit integer
---@field model string Embedding model for the query vector.
---@field dimensions integer Query vector dimensionality.
---@field filter table<string, string|number|boolean>? Metadata equality filter (AND).
---@field min_score number? Inclusive minimum score in the store's own score scale; requires supports_min_score.

---@class AitherVectorSearchResult
---@field document AitherDocument
---@field score number Adapter-defined score; results are returned in relevance order.

---@class AitherScannedEntry
---@field document AitherDocument Stored document, including text and metadata.
---@field model string Embedding model that generated the stored vector.
---@field dimensions integer Stored vector dimensionality.

---@class AitherScanEntriesOptions : AitherVectorStoreOptions
---@field limit integer Maximum entries plus tombstoned IDs per page.
---@field cursor string? Opaque cursor from the previous page.
---@field allow_missing boolean? Scan a not-yet-created table or collection as empty without creating it; used for the target snapshot of a source migration.

---@class AitherScanEntriesPage
---@field entries AitherScannedEntry[]
---@field tombstoned_ids string[]? IDs deleted from this store and not present as entries; entries plus tombstoned IDs stay within the page limit and share the cursor. Stores without tombstones omit the field.
---@field next_cursor string? Present when another page exists.

---@class AitherPruneTombstonesOptions
---@field retention_seconds number? Override the store retention window for this call; zero prunes every timestamped tombstone.
---@field now_epoch_seconds number? Pin the clock for this call, for tests and backfill runs.

---@class AitherPruneTombstonesResult
---@field pruned integer Tombstones removed because they were older than the retention window.
---@field backfilled integer Tombstones recorded before timestamps existed that gained a deletion time instead of being dropped.

---@class AitherEmbeddingMigrationOptions
---@field source table? Old VectorStore configuration or instance; omit to inspect or reindex the configured store in place.
---@field batch_size integer? Scan page and embedding batch size; defaults to 32.
---@field model string? Expected embedding model; provide with dimensions as an assertion verified against the provider probe.
---@field dimensions integer? Expected embedding dimensions; provide with model and verified the same way.

---@class AitherReindexEmbeddingsOptions : AitherEmbeddingMigrationOptions
---@field delete_stale boolean? With source, delete migrated entries that are still on the old model in the source after success.

---@class AitherStaleModelCount
---@field model string
---@field dimensions integer
---@field count integer

---@class AitherEmbeddingIndexStatus
---@field model string Current embedding model.
---@field dimensions integer Current embedding dimensions.
---@field total integer Stored entries scanned.
---@field matching integer Entries already on the current model and dimensions.
---@field stale integer Entries search cannot match with the current model.
---@field tombstones integer Tombstoned IDs recorded in the scanned store.
---@field stale_models AitherStaleModelCount[] Stale entries grouped by model and dimensions.
---@field store_dimensions integer? Fixed dimensions of the configured store, when it declares them.
---@field target_accepts_dimensions boolean False when the configured store is fixed at other dimensions.

---@class AitherReindexEmbeddingsResult
---@field model string Embedding model entries were reindexed with.
---@field dimensions integer Embedding dimensions entries were reindexed with.
---@field scanned integer Stored entries scanned in the source.
---@field reindexed integer Entries embedded and upserted into the configured store.
---@field skipped_matching integer Entries already current in the target and left untouched.
---@field skipped_tombstoned integer Source entries skipped because the ID was deleted from the target store, which recorded a tombstone.
---@field deleted_stale integer Source entries deleted after migration when delete_stale was set.

---@class AitherVectorStore
---@field upsert fun(self: AitherVectorStore, entries: AitherVectorStoreEntry[], options?: AitherVectorStoreOptions)
---@field search fun(self: AitherVectorStore, vector: number[], options: AitherVectorStoreSearchOptions): AitherVectorSearchResult[]
---@field delete? fun(self: AitherVectorStore, document_ids: string[], options?: AitherVectorStoreOptions): integer, string? Delete documents by ID and record a tombstone for every requested ID, even one not present, so a later source migration does not re-add it; returns the number of documents actually present and removed. An explicit upsert clears the tombstone.
---@field delete_matching? fun(self: AitherVectorStore, filter: table, options?: table): integer, string? Delete documents whose metadata matches the equality filter, honoring options.exclude_ids, and record a tombstone for every document removed.
---@field scan_entries? fun(self: AitherVectorStore, options: AitherScanEntriesOptions): AitherScanEntriesPage Page stored documents with their embedding model and dimensions, without vectors, plus tombstoned IDs, for embedding migration.
---@field prune_tombstones? fun(self: AitherVectorStore, options?: AitherPruneTombstonesOptions): AitherPruneTombstonesResult Remove tombstones older than the retention window (tombstone_retention_seconds store option, default 30 days) and backfill a deletion time onto tombstones recorded before timestamps existed. Built-in stores also prune opportunistically on writes.
---@field tombstone_retention_seconds? number Configured tombstone retention window in seconds, when the store prunes tombstones.
---@field dimensions? integer Fixed vector dimensions of the store, when the backend enforces one size.
---@field supports_metadata_filter? boolean True when search honors options.filter.
---@field supports_min_score? boolean True when search honors options.min_score inclusively in its own score scale.
---@field close? fun(self: AitherVectorStore)

---@class AitherSessionStoreOptions
---@field max_turns integer Maximum retained conversation turns.
---@field timeout number Request timeout in seconds.
---@field total_timeout number Total operation timeout in seconds.
---@field idempotency_key string? Adapter deduplication key for retried writes.

---@class AitheronSessionStore
---@field load fun(self: AitheronSessionStore, session_id: string, options: AitherSessionStoreOptions): AitherChatMessage[] Returns complete turns in chronological order; throw on failure.
---@field append_turn fun(self: AitheronSessionStore, session_id: string, user_message: AitherChatMessage, assistant_message: AitherChatMessage, options: AitherSessionStoreOptions, tool_messages?: AitherChatMessage[]): boolean?, string? Return false and an error on failure; deduplicate writes with a supplied idempotency_key.
---@field clear fun(self: AitheronSessionStore, session_id: string, options: AitherSessionStoreOptions): boolean?, string? Return false and an error on failure.
---@field delete fun(self: AitheronSessionStore, session_id: string, options: AitherSessionStoreOptions): boolean?, string? Return false and an error on failure.
---@field close? fun(self: AitheronSessionStore)

---@class AitherPersistenceOutboxOptions
---@field path string Writable outbox state file in an existing directory.
---@field max_bytes integer? Maximum serialized local queue size; defaults to 16 MiB.
---@field retry_base_delay integer? Initial retry delay in seconds; defaults to 1.
---@field retry_max_delay integer? Maximum retry delay in seconds; defaults to 60.
---@field max_batch integer? Maximum operations attempted by one retry call; defaults to 16.
---@field idempotency_namespace string? Stable prefix used for session append keys.

---@class AitherPersistenceProviderConfig
---@field provider string
---@field module_path string?
---@field write_policy "fail_fast"|"outbox"? Defaults to fail_fast.
---@field outbox AitherPersistenceOutboxOptions? Required for write_policy = outbox.

---@class AitherProviderRetryOptions
---@field max_attempts integer? Maximum attempts including the first; defaults to 3.
---@field base_delay number? Initial backoff delay in seconds; defaults to 1.
---@field max_delay number? Backoff cap in seconds; defaults to 30.
---@field jitter number? Symmetric jitter ratio from 0 to 1; defaults to 0.2.

---@class AitherProviderCircuitBreakerOptions
---@field failure_threshold integer? Consecutive retryable failures that open the circuit; defaults to 5.
---@field reset_timeout number? Seconds before a half-open probe; defaults to 30.
---@field half_open_max_calls integer? Concurrent half-open probes; defaults to 1.

---@class AitherProviderRateLimitOptions
---@field requests_per_second number Token refill rate; one token per attempt.
---@field burst integer? Token-bucket capacity; defaults to ceil(requests_per_second).

---@class AitherProviderResilienceOptions
---@field retry AitherProviderRetryOptions?
---@field circuit_breaker AitherProviderCircuitBreakerOptions?
---@field rate_limit AitherProviderRateLimitOptions?

---@class AitherModelProviderConfig
---@field provider string
---@field module_path string?
---@field timeout number? Per-provider total attempt budget in seconds.
---@field resilience AitherProviderResilienceOptions?
---@field fallbacks AitherModelProviderConfig[]? Ordered fallbacks; nested fallbacks are not allowed.

---@class AitherPersistenceRetryResult
---@field attempted integer
---@field delivered integer
---@field remaining integer
---@field last_error string?

---@class AitherPersistenceStatus
---@field pending integer
---@field failed integer
---@field oldest_pending_sequence integer?
---@field last_error string?
---@field bytes integer
---@field max_bytes integer?

---@class AitherChatModel
---@field supports_worker_transport? boolean
---@field supports_tools? boolean
---@field supports_structured_output? boolean
---@field supported_content_types? table<string, true> Typed content part types the provider can represent (text, image, audio, reasoning); undeclared custom providers validate for themselves.
---@field service_option_allowlist? table<string, true>
---@field top_level_options? table<string, true> Provider-specific chat options that stay at the top level of the provider call instead of the generation `options` sub-table (think, thinking, reasoning, ...).
---@field ready_async? fun(self: AitherChatModel, options: table): boolean
---@field chat fun(self: AitherChatModel, messages: AitherChatMessage[], options: table): AitherChatModelResponse
---@field chat_stream? fun(self: AitherChatModel, messages: AitherChatMessage[], options: table): AitherChatModelStream

---@class AitherChatModelResponse
---@field message AitherChatMessage
---@field model string
---@field finish_reason string?
---@field usage AitherChatUsage?

---@alias AitherContentPart table Typed part: { type = "text", text } | { type = "image", media_type, data } | { type = "image", url } | { type = "audio", media_type, data } | { type = "reasoning", text?, provider?, provider_state? }

---@class AitherChatMessage
---@field role AitherChatMessageRole
---@field content string|AitherContentPart[]|table Plain text, typed parts, or structured tool-result JSON (tool role only).
---@field tool_calls? AitherChatToolCall[]
---@field tool_call_id? string

---@class AitherChatToolCall
---@field id string
---@field name string
---@field arguments table

---@class AitherChatUsage
---@field prompt_tokens number?
---@field completion_tokens number?
---@field total_tokens number?

---@class AitherChatResponse : AitherChatModelResponse
---@field parsed any?

---@class AitherChatStreamEvent
---@field type "delta"|"reasoning_delta"|"completed"|"tool_call_started"|"tool_call_finished"|"step_started"|"step_completed"|"approval_requested"|"tool_calls_requested"|"stopped"
---@field content string?
---@field response AitherChatResponse?
---@field result AitherAgentRunResult? Terminal agent run result.
---@field step integer? Agent step the event belongs to.
---@field attempt integer? Tool attempt within the step batch.
---@field approvals AitherToolApprovalRequest[]? Pending approval batch.
---@field calls AitherHostToolRequest[]? Pending host tool batch.
---@field tool_calls integer? Tool calls in the completed step batch.
---@field finish_reason string?
---@field error_code string?
---@field id string?
---@field name string?
---@field ok boolean?
---@field duration_ms number?

---@class AitherToolApprovalRequest
---@field id string Tool call identifier.
---@field name string Tool name.
---@field arguments table Validated tool arguments after hooks.
---@field timeout_ms integer Approval decision deadline.
---@field step integer? Present when passed to a Lua approval handler.

---@class AitherHostToolRequest
---@field id string Tool call identifier.
---@field name string Tool name.
---@field arguments table Validated tool arguments after hooks.
---@field timeout_ms integer Host handler deadline.
---@field attempt integer Tool attempt within the step batch.

---@class AitherAgentApprovalOptions
---@field tools string[]? Tools that require host approval before execution.
---@field timeout_ms integer? Approval decision deadline; defaults to 30000.
---@field handler fun(request: AitherToolApprovalRequest): boolean|table? Lua run_agent approval callback.

---@class AitherAgentRunOptions
---@field max_steps integer? Maximum provider calls; defaults to 8.
---@field max_tool_calls integer? Maximum tool executions including retries; defaults to the Runtime max_tool_steps.
---@field max_total_tokens integer? Maximum summed provider-reported tokens.
---@field max_duration_ms integer? Run deadline; caps total_timeout.
---@field approval AitherAgentApprovalOptions?
---@field tool_retries table<string, integer>? Per-tool retry budget for execution failures; defaults to 0.
---@field on_event fun(event: AitherChatStreamEvent)? Lua run_agent step event observer.

---@alias AitherAgentStopReason "completed"|"max_steps"|"approval_denied"|"tool_budget_exhausted"|"token_budget_exhausted"|"deadline_exceeded"|"cancelled"|"provider_error"

---@class AitherAgentRunError
---@field code string
---@field message string
---@field tool string?
---@field call_id string?

---@class AitherAgentRunResult
---@field stop_reason AitherAgentStopReason
---@field steps integer Provider calls made.
---@field tool_calls integer Tool executions attempted, including retries.
---@field response AitherChatResponse? Final response when completed.
---@field last_response AitherChatResponse? Most recent provider response.
---@field tool_messages AitherChatMessage[] Assistant tool-call and tool result messages.
---@field messages AitherChatMessage[] Full working transcript at the stop point.
---@field usage AitherChatUsage? Summed provider-reported usage.
---@field error AitherAgentRunError? Structured failure when not completed.

---@class AitherChatModelStream
---@field next fun(self: AitherChatModelStream): AitherChatStreamEvent?
---@field close fun(self: AitherChatModelStream)

---@class AitherChatStream : AitherChatModelStream

---@class AitherEmbeddingResponse
---@field vector number[]
---@field model string
---@field dimensions number

return Config
