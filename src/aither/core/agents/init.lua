local Chat = require("aither.core.chat")
local Content = require("aither.core.chat.content")
local Retrieval = require("aither.core.retrieval")
local ToolLoop = require("aither.core.chat.tool_loop")
local AgentChatStream = require("aither.core.agents.chat_stream")
local TokenCounter = require("aither.core.agents.token_counter")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local Observability = require("aither.core.observability")
local Cancellation = require("aither.transport.cancellation")

local Agents = {}
local AgentManager = {}
AgentManager.__index = AgentManager

-- Resident state flags, packed into one integer field (aitheron.flags)
-- instead of loose boolean and mode fields on every resident. The field
-- is absent when no flag is set. Compaction summarization is a two-bit
-- mode starting at SUMMARIZATION_SHIFT; the public snapshot expands the
-- bitfield back into the normalized compaction and memory tables.
local FLAG_COMPACTION_ENABLED = 1
local FLAG_MEMORY_ENABLED = 2
local FLAG_MEMORY_WRITE_EXPLICIT = 4
local SUMMARIZATION_SHIFT = 3
local SUMMARIZATION_CODES = { provider = 0, deterministic = 1, off = 2 }
local SUMMARIZATION_NAMES = { [0] = "provider", "deterministic", "off" }

local function has_flag(aitheron, flag)
    return ((aitheron.flags or 0) & flag) ~= 0
end

local function summarization_mode(aitheron)
    local code = ((aitheron.flags or 0) >> SUMMARIZATION_SHIFT) & 3
    return SUMMARIZATION_NAMES[code]
end

-- Observability state is allocated on first use, not at creation: most
-- residents never compact, remember, or emit a context event, and each
-- eager table costs heap for every resident. The context usage snapshot
-- synthesizes zeroed stats while these are still absent.
local function compaction_stats(aitheron)
    local stats = aitheron.compaction_stats
    if not stats then
        stats = {
            count = 0,
            turns_compacted = 0,
            tokens_before = 0,
            tokens_after = 0,
            tokens_saved = 0,
            summarization_failures = 0
        }
        aitheron.compaction_stats = stats
    end
    return stats
end

local function memory_stats(aitheron)
    local stats = aitheron.memory_stats
    if not stats then
        stats = {
            writes = 0,
            retrievals = 0,
            retrieved = 0,
            retrieval_failures = 0,
            last_retrieved = 0
        }
        aitheron.memory_stats = stats
    end
    return stats
end

local function copy_value(value, copies)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end

    copies = copies or {}
    if copies[value] then
        return copies[value]
    end

    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[copy_value(key, copies)] = copy_value(item, copies)
    end

    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end
    return copy
end

local function copy_message(message)
    local copy = {
        role = message.role,
        content = copy_value(message.content)
    }
    for _, key in ipairs({ "tool_calls", "tool_call_id" }) do
        if message[key] ~= nil then
            copy[key] = copy_value(message[key])
        end
    end
    return copy
end

---@class AitheronCompactionConfig
---@field enabled boolean? Defaults to true when the compaction table is present.
---@field summarization "provider"|"deterministic"|"off"? How compacted turns are summarized; defaults to "provider". "off" drops old turns without a summary.
---@field keep_recent_turns integer? Recent turns kept verbatim when compaction runs; defaults to 4.

---@class AitheronMemoryConfig
---@field enabled boolean? Defaults to true when the memory table is present.
---@field write_policy "explicit"|"off"? "explicit" allows runtime:aitheron_remember writes; "off" refuses them. Defaults to "explicit". Nothing is ever remembered silently.
---@field retrieve_limit integer? Maximum memory facts retrieved per turn; defaults to 5.

---@class AitheronConfig
---@field name string
---@field instructions string?
---@field session_id string? Stable host-provided ID required when session_store is configured, and the long-term memory namespace when memory is enabled.
---@field provider string? Name of a chat provider declared in the Runtime chat_providers configuration; defaults to the Runtime-level chat provider.
---@field provider_options table? Provider-specific options merged over the Runtime-level options.
---@field tools string[]? Allowed subset of Runtime-registered tool names for this Aitheron.
---@field context_budget integer? Maximum estimated token budget for this Aitheron's context.
---@field token_counter AitherTokenCounterSpec? Counter for this Aitheron; defaults to the Runtime-level counter.
---@field compaction AitheronCompactionConfig? History compaction; requires context_budget when enabled.
---@field memory AitheronMemoryConfig? Long-term memory backed by the Runtime VectorStore; requires session_id, a vector_store with metadata filter support, and an embedding provider when enabled.

---@class AitheronBatchResult
---@field id integer? Created aitheron ID when successful.
---@field error string? Error message when creation failed.

---@class AitheronManager
---@field max_resident_aitherons integer
---@field max_history_turns integer
---@field chat_provider AitherChatModel?
---@field session_store AitheronSessionStore?
---@field timeout number
---@field total_timeout number
---@field next_id integer
---@field active_count integer
---@field aitherons table<integer, Aitheron>
---@field active_streams table<integer, table>
---@field active_session_ids table<string, integer>
---@field tool_registry AitherToolRegistry?
---@field create fun(self: AitheronManager, config: AitheronConfig): integer
---@field create_batch fun(self: AitheronManager, configs: AitheronConfig[]): AitheronBatchResult[]
---@field chat fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field run_agent fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherAgentRunResult
---@field agent_stream fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field chat_stream fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field chat_stream_deferred fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field append_history_turn fun(self: AitheronManager, id: integer, user_message: AitherChatMessage, assistant_message: AitherChatMessage)
---@field remember fun(self: AitheronManager, id: integer, text: string): string
---@field context_usage fun(self: AitheronManager, id: integer): table
---@field clear_history fun(self: AitheronManager, id: integer)
---@field delete_session fun(self: AitheronManager, session_id: string)
---@field destroy fun(self: AitheronManager, id: integer)
---@field destroy_all fun(self: AitheronManager)

---@class Aitheron
---@field name string
---@field instructions string
---@field history AitherChatMessage[]
---@field session_id string?
---@field provider string? Declared named chat provider selected at creation.
---@field chat_provider AitherChatModel? Instance resolved from provider at creation.
---@field provider_options table?
---@field allowed_tools string[]?
---@field flags integer? Packed resident state flags; absent when zero.
---@field compaction_keep_recent_turns integer? Present when compaction was declared.
---@field memory_retrieve_limit integer? Present when memory was declared.
---@field compacted_summary string? Resident summary of compacted turns.

---@param max_resident_aitherons integer
---@param chat_provider AitherChatModel?
---@param timeout number
---@param total_timeout number
---@param max_history_turns integer
---@param tool_registry AitherToolRegistry?
---@param named_chat_providers table<string, AitherChatModel>? Resolved named chat providers, filled in place by the Runtime.
---@return AitheronManager
function Agents.new(
    max_resident_aitherons,
    chat_provider,
    timeout,
    total_timeout,
    max_history_turns,
    session_store,
    tool_runtime,
    tool_registry,
    named_chat_providers,
    has_chat_provider,
    default_token_counter,
    resolve_token_counter,
    retrieval_config
)
    return setmetatable({
        max_resident_aitherons = max_resident_aitherons,
        max_history_turns = max_history_turns,
        chat_provider = chat_provider,
        session_store = session_store,
        tool_runtime = tool_runtime,
        tool_registry = tool_registry,
        named_chat_providers = named_chat_providers or {},
        has_chat_provider = has_chat_provider,
        default_token_counter = default_token_counter,
        resolve_token_counter = resolve_token_counter,
        -- Live Runtime config reference: vector_store and
        -- embedding_provider may only resolve after the manager exists
        -- (deferred provider registration), so memory checks read the
        -- current fields instead of a snapshot taken here.
        retrieval_config = retrieval_config,
        timeout = timeout,
        total_timeout = total_timeout,
        next_id = 0,
        active_count = 0,
        aitherons = {},
        active_streams = {},
        active_session_ids = {}
    }, AgentManager)
end

--- Resolve an Aitheron provider name to its declared instance.
--- Returns the instance, or nil plus an error message. A name is only
--- valid when the Runtime config declares it under chat_providers; a
--- bundled provider type name such as "ollama" is not an instance and
--- does not resolve on its own.
local function resolve_named_provider(self, config)
    if config.provider == nil then
        return nil, nil
    end
    if type(config.provider) ~= "string" or config.provider == "" then
        return nil, "Aitheron provider must be a non-empty string"
    end
    local provider = self.named_chat_providers[config.provider]
    if not provider then
        return nil, "Unknown provider '" .. tostring(config.provider)
            .. "' for Aitheron '" .. config.name
            .. "': declare it in the Runtime chat_providers configuration"
    end
    return provider, nil
end

--- Whether the Aitheron would be offered any tool: its explicit subset
--- when declared, otherwise every tool allowed at the Runtime level.
local function effective_tools_offered(self, config)
    if config.tools ~= nil then
        return #config.tools > 0
    end
    if not self.tool_registry then
        return false
    end
    for _, name in ipairs(self.tool_registry:list()) do
        local tool = self.tool_registry:find(name)
        if tool and tool.allowed then
            return true
        end
    end
    return false
end

local function session_store_options(self)
    return {
        max_turns = self.max_history_turns,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }
end

local function copy_history(history, max_turns)
    if type(history) ~= "table" then
        error("SessionStore.load must return a message array", 3)
    end

    local length = #history
    local count = 0
    for index in pairs(history) do
        if not Validation.is_positive_integer(index)
            or index > length then
            error("SessionStore.load returned an invalid message array", 3)
        end
        count = count + 1
    end
    if count ~= length or length % 2 ~= 0 then
        error("SessionStore.load must return complete user/assistant turns", 3)
    end

    for index = 1, length, 2 do
        local user_message = history[index]
        local assistant_message = history[index + 1]
        if type(user_message) ~= "table"
            or user_message.role ~= "user"
            or (type(user_message.content) ~= "string"
                and type(user_message.content) ~= "table") then
            error("SessionStore.load returned an invalid user message", 3)
        end
        if type(assistant_message) ~= "table"
            or assistant_message.role ~= "assistant"
            or (type(assistant_message.content) ~= "string"
                and type(assistant_message.content) ~= "table") then
            error("SessionStore.load returned an invalid assistant message", 3)
        end
    end

    local first = math.max(1, length - max_turns * 2 + 1)
    if first % 2 == 0 then
        first = first + 1
    end
    local result = {}
    for index = first, length, 2 do
        local user_message = history[index]
        local assistant_message = history[index + 1]
        result[#result + 1] = copy_message(user_message)
        local tool_messages = assistant_message._aither_tool_messages
        if tool_messages ~= nil then
            if type(tool_messages) ~= "table" then
                error("SessionStore.load returned invalid tool messages", 3)
            end
            local is_dense = Validation.is_dense_array(tool_messages)
            if not is_dense then
                error("SessionStore.load returned invalid tool messages", 3)
            end
            for _, tool_message in ipairs(tool_messages) do
                if type(tool_message) ~= "table"
                    or (tool_message.role ~= "assistant" and tool_message.role ~= "tool")
                    or (type(tool_message.content) ~= "string"
                        and type(tool_message.content) ~= "table") then
                    error("SessionStore.load returned an invalid tool message", 3)
                end
                result[#result + 1] = copy_message(tool_message)
            end
        end
        result[#result + 1] = copy_message(assistant_message)
    end
    return result
end

local function new_counter_state(aitheron)
    return TokenCounter.new_state(aitheron.token_counter, function(message)
        aitheron.token_counter_errors = (aitheron.token_counter_errors or 0) + 1
        aitheron.token_counter_last_error = message
    end)
end

-- Resolves the counter for a new Aitheron: its own spec when configured,
-- otherwise the Runtime-level default. Returns the counter (nil for the
-- fallback estimate) or nil plus an error message for an invalid spec or an
-- unknown registered name, so misconfiguration fails at creation time
-- instead of silently estimating with the wrong tokenizer.
local function resolve_aitheron_counter(self, config)
    local spec = config.token_counter
    if spec == nil then
        spec = self.default_token_counter
    end
    if spec == nil then
        return nil
    end
    if not self.resolve_token_counter then
        return TokenCounter.resolve(spec, nil)
    end
    return self.resolve_token_counter(spec)
end

local AITHERON_CONFIG_KEYS = {
    name = true,
    instructions = true,
    session_id = true,
    provider = true,
    provider_options = true,
    tools = true,
    context_budget = true,
    token_counter = true,
    compaction = true,
    memory = true
}

-- Unknown keys fail at creation instead of being silently dropped, so a
-- typo such as `instruction` cannot quietly discard the declared policy.
-- Returns an error message, or nil when every key is supported.
local function validate_aitheron_config_keys(config)
    for key in pairs(config) do
        if not AITHERON_CONFIG_KEYS[key] then
            return "Aitheron configuration contains an unsupported option: "
                .. tostring(key)
        end
    end
    return nil
end

--- Validates and normalizes the optional compaction config. Returns the
-- normalized table (nil when compaction was not declared), or nil plus an
-- error message. Declaring the table enables compaction unless enabled is
-- explicitly false; an enabled compaction requires a context_budget,
-- because crossing that budget is what triggers it.
local function validate_compaction_config(config)
    local compaction = config.compaction
    if compaction == nil then
        return nil
    end
    if type(compaction) ~= "table" then
        return nil, "Aitheron compaction must be a table"
    end
    for key in pairs(compaction) do
        if key ~= "enabled" and key ~= "summarization"
            and key ~= "keep_recent_turns" then
            return nil, "Aitheron compaction contains an unsupported option: "
                .. tostring(key)
        end
    end
    local enabled = compaction.enabled
    if enabled == nil then
        enabled = true
    elseif type(enabled) ~= "boolean" then
        return nil, "Aitheron compaction.enabled must be a boolean"
    end
    local summarization = compaction.summarization or "provider"
    if summarization ~= "provider" and summarization ~= "deterministic"
        and summarization ~= "off" then
        return nil, "Aitheron compaction.summarization must be "
            .. "\"provider\", \"deterministic\", or \"off\""
    end
    local keep_recent_turns = compaction.keep_recent_turns
    if keep_recent_turns == nil then
        keep_recent_turns = 4
    elseif not Validation.is_non_negative_integer(keep_recent_turns) then
        return nil, "Aitheron compaction.keep_recent_turns must be a "
            .. "non-negative integer"
    end
    if enabled and config.context_budget == nil then
        return nil, "Aitheron compaction requires context_budget when enabled"
    end
    return {
        enabled = enabled,
        summarization = summarization,
        keep_recent_turns = keep_recent_turns
    }
end

--- Validates and normalizes the optional long-term memory config. Returns
-- the normalized table (nil when memory was not declared), or nil plus an
-- error message. Enabled memory fails at creation when its prerequisites
-- are missing instead of degrading silently on the first turn: a stable
-- session_id as the memory namespace, a VectorStore that honors metadata
-- filters (the isolation boundary between Aitherons), and an embedding
-- provider to index and query facts.
local function validate_memory_config(self, config)
    local memory = config.memory
    if memory == nil then
        return nil
    end
    if type(memory) ~= "table" then
        return nil, "Aitheron memory must be a table"
    end
    for key in pairs(memory) do
        if key ~= "enabled" and key ~= "write_policy"
            and key ~= "retrieve_limit" then
            return nil, "Aitheron memory contains an unsupported option: "
                .. tostring(key)
        end
    end
    local enabled = memory.enabled
    if enabled == nil then
        enabled = true
    elseif type(enabled) ~= "boolean" then
        return nil, "Aitheron memory.enabled must be a boolean"
    end
    local write_policy = memory.write_policy or "explicit"
    if write_policy ~= "explicit" and write_policy ~= "off" then
        return nil, "Aitheron memory.write_policy must be "
            .. "\"explicit\" or \"off\""
    end
    local retrieve_limit = memory.retrieve_limit
    if retrieve_limit == nil then
        retrieve_limit = 5
    elseif not Validation.is_positive_integer(retrieve_limit) then
        return nil, "Aitheron memory.retrieve_limit must be a positive integer"
    end
    if enabled then
        if config.session_id == nil then
            return nil, "Aitheron memory requires a stable session_id "
                .. "when enabled"
        end
        local retrieval_config = self.retrieval_config
        if not retrieval_config or not retrieval_config.vector_store then
            return nil, "Aitheron memory requires a configured vector_store"
        end
        if not retrieval_config.embedding_provider then
            return nil, "Aitheron memory requires a configured "
                .. "embedding_provider"
        end
        if retrieval_config.vector_store.supports_metadata_filter ~= true then
            return nil, "Aitheron memory requires a VectorStore with "
                .. "metadata filter support (supports_metadata_filter)"
        end
    end
    return {
        enabled = enabled,
        write_policy = write_policy,
        retrieve_limit = retrieve_limit
    }
end

-- Single construction site for resident Aitheron state, shared by create
-- and create_batch so the two paths cannot drift apart. Only fields that
-- carry a value are set: listing absent fields with nil values in the
-- constructor preallocates a hash part sized for all of them, which costs
-- several hundred bytes per resident at scale. Normalized compaction and
-- memory policies are flattened into the flags bitfield plus one integer
-- each, instead of a sub-table per policy.
local function build_aitheron(
    config, history, named_provider, token_counter, compaction, memory
)
    local aitheron = {
        name = config.name,
        instructions = config.instructions or "",
        history = history
    }
    if config.session_id ~= nil then
        aitheron.session_id = config.session_id
    end
    if config.provider ~= nil then
        aitheron.provider = config.provider
    end
    if named_provider ~= nil then
        aitheron.chat_provider = named_provider
    end
    if config.provider_options ~= nil then
        aitheron.provider_options = config.provider_options
    end
    if config.tools ~= nil then
        aitheron.allowed_tools = config.tools
    end
    if config.context_budget ~= nil then
        aitheron.context_budget = config.context_budget
    end
    if token_counter ~= nil then
        aitheron.token_counter = token_counter
    end
    local flags = 0
    if compaction then
        if compaction.enabled then
            flags = flags | FLAG_COMPACTION_ENABLED
        end
        flags = flags
            | (SUMMARIZATION_CODES[compaction.summarization]
                << SUMMARIZATION_SHIFT)
        aitheron.compaction_keep_recent_turns = compaction.keep_recent_turns
    end
    if memory then
        if memory.enabled then
            flags = flags | FLAG_MEMORY_ENABLED
        end
        if memory.write_policy == "explicit" then
            flags = flags | FLAG_MEMORY_WRITE_EXPLICIT
        end
        aitheron.memory_retrieve_limit = memory.retrieve_limit
    end
    if flags ~= 0 then
        aitheron.flags = flags
    end
    return aitheron
end

-- Returns the inclusive end index of the atomic unit beginning at start_index.
-- A unit is either a single message, or an assistant message that issued tool
-- calls together with the tool results that immediately follow it.
local function removable_unit_end(messages, start_index)
    local message = messages[start_index]
    if type(message) ~= "table" then
        return start_index
    end
    if message.role == "assistant"
        and type(message.tool_calls) == "table"
        and #message.tool_calls > 0 then
        local end_index = start_index
        while end_index + 1 <= #messages do
            local next_message = messages[end_index + 1]
            if type(next_message) == "table" and next_message.role == "tool" then
                end_index = end_index + 1
            else
                break
            end
        end
        return end_index
    end
    return start_index
end

--- Removes the oldest complete units of a message list until the estimated
-- token count fits within max_tokens. The first system message is always
-- preserved, and tool-call / tool-result pairs are never split: an assistant
-- message that issued tool calls is grouped with the tool results that follow
-- it, so the trim never cuts in the middle of a pair.
local function trim_context_to_budget(messages, max_tokens, counter_state)
    if not max_tokens or max_tokens <= 0 then
        return messages
    end

    local total = TokenCounter.messages_tokens(counter_state, messages)
    if total <= max_tokens then
        return messages
    end

    -- Shallow copy so the caller's list (and the Aitheron history) is not mutated.
    local working = {}
    for _, message in ipairs(messages) do
        working[#working + 1] = message
    end

    -- Preserve the first system message; it is never removed.
    local system_index = nil
    for i, message in ipairs(working) do
        if message.role == "system" then
            system_index = i
            break
        end
    end

    while true do
        local current = TokenCounter.messages_tokens(counter_state, working)
        if current <= max_tokens then
            break
        end
        local start_index = (system_index or 0) + 1
        if start_index > #working then
            break -- only the system message remains
        end

        local end_index = removable_unit_end(working, start_index)
        for i = end_index, start_index, -1 do
            table.remove(working, i)
        end
    end

    return working
end

---@param config AitheronConfig
---@return integer aitheron_id
function AgentManager:create(config)
    if type(config) ~= "table"
        or not Validation.is_non_empty_string(config.name) then
        error("Aitheron requires a non-empty name", 2)
    end
    local config_keys_error = validate_aitheron_config_keys(config)
    if config_keys_error then
        error(config_keys_error, 2)
    end
    if config.instructions ~= nil and type(config.instructions) ~= "string" then
        error("Agent instructions must be a string", 2)
    end
    if config.session_id ~= nil
        and not Validation.is_non_empty_string(config.session_id) then
        error("Aitheron session_id must be a non-empty string", 2)
    end
    if self.session_store and config.session_id == nil then
        error("Aitheron requires a stable session_id when session_store is configured", 2)
    end
    if self.session_store and self.active_session_ids[config.session_id] then
        error("Aitheron session_id is already active", 2)
    end

    local named_provider, provider_error = resolve_named_provider(self, config)
    if provider_error then
        error(provider_error, 2)
    end

    if config.context_budget ~= nil then
        if not Validation.is_positive_integer(config.context_budget) then
            error("Aitheron context_budget must be a positive integer", 2)
        end
    end

    local token_counter, token_counter_error =
        resolve_aitheron_counter(self, config)
    if token_counter_error then
        error(token_counter_error, 2)
    end

    local compaction, compaction_error = validate_compaction_config(config)
    if compaction_error then
        error(compaction_error, 2)
    end
    local memory, memory_error = validate_memory_config(self, config)
    if memory_error then
        error(memory_error, 2)
    end

    if config.tools ~= nil then
        if type(config.tools) ~= "table" then
            error("Aitheron tools must be a table", 2)
        end
        if not self.tool_registry then
            error(
                "Aitheron tool policy requires a tool registry",
                2
            )
        end
        local seen_tools = {}
        for _, name in ipairs(config.tools) do
            if type(name) ~= "string" or name == "" then
                error("Aitheron tool name must be a non-empty string", 2)
            end
            if seen_tools[name] then
                error(
                    "Duplicate tool name '" .. name .. "' in Aitheron policy",
                    2
                )
            end
            seen_tools[name] = true
            local ok, tool_or_err = pcall(function()
                return self.tool_registry:get(name)
            end)
            if not ok then
                error(
                    "Unknown tool '" .. name .. "' for Aitheron '"
                        .. config.name .. "'",
                    2
                )
            end
            if not tool_or_err.allowed then
                error(
                    "Tool '" .. name .. "' is not allowed for Aitheron '"
                        .. config.name .. "'",
                    2
                )
            end
        end
    end

    if not named_provider and not self.chat_provider then
        error("Cannot create an Aitheron without a chat provider", 2)
    end
    if named_provider and named_provider.supports_tools == false
        and effective_tools_offered(self, config) then
        error(
            "Provider '" .. config.provider
                .. "' does not support tools for Aitheron '" .. config.name .. "'",
            2
        )
    end
    if self.active_count >= self.max_resident_aitherons then
        error("Maximum number of resident Aitherons reached", 2)
    end

    local history = {}
    if self.session_store then
        history = copy_history(
            self.session_store:load(config.session_id, session_store_options(self)),
            self.max_history_turns
        )
    end

    self.next_id = self.next_id + 1
    self.active_count = self.active_count + 1
    self.aitherons[self.next_id] = build_aitheron(
        config, history, named_provider, token_counter, compaction, memory
    )
    if self.session_store then
        self.active_session_ids[config.session_id] = self.next_id
    end
    return self.next_id
end

---@param configs AitheronConfig[]
---@return AitheronBatchResult[]
function AgentManager:create_batch(configs)
    if type(configs) ~= "table"
        or not Validation.is_dense_array(configs) then
        error("create_batch requires a dense array of configs", 2)
    end

    local results = {}
    local session_ids_seen = {}

    for index = 1, #configs do
        local config = configs[index]
        local result = {}

        -- Validate individual config.
        if type(config) ~= "table"
            or not Validation.is_non_empty_string(config.name) then
            result.error = "Aitheron requires a non-empty name"
            results[index] = result
            goto continue
        end
        local config_keys_error = validate_aitheron_config_keys(config)
        if config_keys_error then
            result.error = config_keys_error
            results[index] = result
            goto continue
        end
        if config.instructions ~= nil
            and type(config.instructions) ~= "string" then
            result.error = "Agent instructions must be a string"
            results[index] = result
            goto continue
        end
        if config.session_id ~= nil
            and not Validation.is_non_empty_string(config.session_id) then
            result.error = "Aitheron session_id must be a non-empty string"
            results[index] = result
            goto continue
        end
        if self.session_store and config.session_id == nil then
            result.error = "Aitheron requires a stable session_id when session_store is configured"
            results[index] = result
            goto continue
        end
        if self.session_store and self.active_session_ids[config.session_id] then
            result.error = "Aitheron session_id is already active"
            results[index] = result
            goto continue
        end
        if session_ids_seen[config.session_id] then
            result.error = "Duplicate session_id in batch"
            results[index] = result
            goto continue
        end

        local named_provider, provider_error =
            resolve_named_provider(self, config)
        if provider_error then
            result.error = provider_error
            results[index] = result
            goto continue
        end

        if config.context_budget ~= nil then
            if not Validation.is_positive_integer(config.context_budget) then
                result.error = "Aitheron context_budget must be a positive integer"
                results[index] = result
                goto continue
            end
        end

        local token_counter, token_counter_error =
            resolve_aitheron_counter(self, config)
        if token_counter_error then
            result.error = token_counter_error
            results[index] = result
            goto continue
        end

        local compaction, compaction_error =
            validate_compaction_config(config)
        if compaction_error then
            result.error = compaction_error
            results[index] = result
            goto continue
        end
        local memory, memory_error = validate_memory_config(self, config)
        if memory_error then
            result.error = memory_error
            results[index] = result
            goto continue
        end

        if config.tools ~= nil then
            if type(config.tools) ~= "table" then
                result.error = "Aitheron tools must be a table"
                results[index] = result
                goto continue
            end
            if not self.tool_registry then
                result.error = "Aitheron tool policy requires a tool registry"
                results[index] = result
                goto continue
            end
            local seen_tools = {}
            for _, name in ipairs(config.tools) do
                if type(name) ~= "string" or name == "" then
                    result.error = "Aitheron tool name must be a non-empty string"
                    results[index] = result
                    goto continue
                end
                if seen_tools[name] then
                    result.error = "Duplicate tool name '" .. name .. "' in Aitheron policy"
                    results[index] = result
                    goto continue
                end
                seen_tools[name] = true
                local ok, tool_or_err = pcall(function()
                    return self.tool_registry:get(name)
                end)
                if not ok then
                    result.error = "Unknown tool '" .. name .. "' for Aitheron '"
                        .. config.name .. "'"
                    results[index] = result
                    goto continue
                end
                if not tool_or_err.allowed then
                    result.error = "Tool '" .. name .. "' is not allowed for Aitheron '"
                        .. config.name .. "'"
                    results[index] = result
                    goto continue
                end
            end
        end

        if not named_provider and not self.chat_provider then
            result.error = "Cannot create an Aitheron without a chat provider"
            results[index] = result
            goto continue
        end
        if named_provider and named_provider.supports_tools == false
            and effective_tools_offered(self, config) then
            result.error = "Provider '" .. config.provider
                .. "' does not support tools for Aitheron '" .. config.name .. "'"
            results[index] = result
            goto continue
        end
        -- active_count already counts every Aitheron created earlier in
        -- this batch, and failed entries never incremented it, so the
        -- capacity check is the same one create() makes. Adding the
        -- batch index would double-count successes, reject batches that
        -- fit, and still admit one resident past the cap.
        if self.active_count >= self.max_resident_aitherons then
            result.error = "Maximum number of resident Aitherons reached"
            results[index] = result
            goto continue
        end

        local history = {}
        if self.session_store then
            history = copy_history(
                self.session_store:load(config.session_id, session_store_options(self)),
                self.max_history_turns
            )
        end

        self.next_id = self.next_id + 1
        self.active_count = self.active_count + 1
        self.aitherons[self.next_id] = build_aitheron(
            config, history, named_provider, token_counter, compaction, memory
        )
        if self.session_store then
            self.active_session_ids[config.session_id] = self.next_id
            session_ids_seen[config.session_id] = true
        end
        result.id = self.next_id
        results[index] = result

        ::continue::
    end

    return results
end


--- Bounded recent context events (compaction and memory) kept on the
-- Aitheron for observability through the context usage snapshot.
local MAX_CONTEXT_EVENTS = 32

local function record_context_event(aitheron, event)
    local events = aitheron.context_events
    if not events then
        events = {}
        aitheron.context_events = events
    end
    events[#events + 1] = event
    while #events > MAX_CONTEXT_EVENTS do
        table.remove(events, 1)
    end
end

local SUMMARY_BLOCK_HEADER = "Summary of earlier conversation (compacted):\n"
local MEMORY_BLOCK_HEADER = "Relevant long-term memory:\n"

local function summary_block_message(summary_text)
    return {
        role = "system",
        content = SUMMARY_BLOCK_HEADER .. summary_text
    }
end

-- Plain text of a message for transcripts and memory queries: string
-- content, text parts of typed content, and tool call names. Reasoning
-- parts are sensitive provider state, never summarizable text, and
-- media parts carry no text; both are skipped.
local function message_text(message)
    local parts = {}
    if type(message.content) == "string" then
        parts[#parts + 1] = message.content
    elseif type(message.content) == "table" then
        for _, block in ipairs(message.content) do
            if type(block) == "table"
                and block.type == "text"
                and type(block.text) == "string" then
                parts[#parts + 1] = block.text
            end
        end
    end
    if type(message.tool_calls) == "table" then
        for _, call in ipairs(message.tool_calls) do
            if type(call) == "table" and type(call.name) == "string" then
                parts[#parts + 1] = "[tool call: " .. call.name .. "]"
            end
        end
    end
    return table.concat(parts, " ")
end

local function collapse_text(text, max_chars)
    local collapsed = text:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    if max_chars and #collapsed > max_chars then
        collapsed = collapsed:sub(1, math.max(0, max_chars - 3)) .. "..."
    end
    return collapsed
end

local function transcript_lines(messages, per_message_chars)
    local lines = {}
    for _, message in ipairs(messages) do
        local text = collapse_text(message_text(message), per_message_chars)
        if text ~= "" then
            lines[#lines + 1] = message.role .. ": " .. text
        end
    end
    return lines
end

-- Truncates block text until its system block fits the token cap.
-- Proportional cuts keep most of a slightly oversized text instead of
-- discarding half of it.
local function bound_block_text(header, text, counter_state, max_tokens)
    local bounded = text
    for _ = 1, 16 do
        local tokens = TokenCounter.message_tokens(counter_state, {
            role = "system",
            content = header .. bounded
        })
        if tokens <= max_tokens or bounded == "" then
            return bounded
        end
        local ratio = max_tokens / tokens
        local new_length = math.floor(#bounded * ratio * 0.95)
        if new_length >= #bounded then
            new_length = #bounded - 1
        end
        if new_length <= 0 then
            return ""
        end
        local cut = bounded:sub(1, new_length)
        local last_space = cut:match("^.*()%s")
        if last_space and last_space > new_length / 2 then
            cut = cut:sub(1, last_space - 1)
        end
        bounded = cut
    end
    return bounded
end

local function bound_summary_text(text, counter_state, max_tokens)
    return bound_block_text(
        SUMMARY_BLOCK_HEADER, text, counter_state, max_tokens)
end

-- Deterministic extractive summary: the previous summary followed by
-- one collapsed line per compacted message, dropping the oldest lines
-- first until the block fits the token cap. This is both the
-- "deterministic" summarization mode and the fallback when provider
-- summarization fails or returns an invalid summary, so compaction
-- never depends on the provider being reachable.
local function deterministic_summary(
    previous_summary, old_messages, counter_state, max_tokens
)
    local parts = {}
    if previous_summary and previous_summary ~= "" then
        parts[#parts + 1] = previous_summary
    end
    local first_line = #parts + 1
    for _, line in ipairs(transcript_lines(old_messages, 200)) do
        parts[#parts + 1] = line
    end
    local function fits()
        return TokenCounter.message_tokens(
            counter_state,
            summary_block_message(table.concat(parts, "\n"))
        ) <= max_tokens
    end
    while #parts >= first_line and not fits() do
        table.remove(parts, first_line)
    end
    local text = table.concat(parts, "\n")
    return bound_summary_text(text, counter_state, max_tokens)
end

local SUMMARIZATION_TRANSCRIPT_MAX_CHARS = 32000

-- Provider-backed summarization through the Aitheron's own chat
-- provider. Returns the summary text, or nil plus an error message.
-- This is a direct synchronous provider call: it does not run the tool
-- loop and does not fire chat hooks; the compaction event records it.
local function provider_summary(self, aitheron, provider, previous_summary, old_messages, context)
    local transcript = table.concat(transcript_lines(old_messages, 500), "\n")
    if #transcript > SUMMARIZATION_TRANSCRIPT_MAX_CHARS then
        transcript = transcript:sub(1, SUMMARIZATION_TRANSCRIPT_MAX_CHARS)
            .. "\n[transcript truncated]"
    end
    local prompt = "Summarize these earlier conversation turns compactly, "
        .. "preserving facts, decisions, names, numbers, and open tasks. "
        .. "Output only the summary.\n\n"
    if previous_summary and previous_summary ~= "" then
        prompt = prompt .. "Previous summary:\n" .. previous_summary .. "\n\n"
    end
    prompt = prompt .. "Conversation turns:\n" .. transcript

    local options
    if aitheron.provider_options then
        options = {}
        for key, value in pairs(aitheron.provider_options) do
            options[key] = value
        end
    end
    local tracker = self.tool_runtime
        and self.tool_runtime.observability or nil
    local span_id = tracker and tracker:new_span_id() or nil
    local started = tracker and tracker:now_ms() or 0
    local summary_messages = {
        {
            role = "system",
            content = "You summarize earlier conversation turns for an "
                .. "AI agent so they can be replaced by a compact summary."
        },
        { role = "user", content = prompt }
    }
    local ok, response = pcall(Chat.complete, {
        chat_provider = provider,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }, summary_messages, options)
    if tracker then
        local provider_name, model = Observability.provider_identity(
            provider, context and context.provider_name)
        if ok then
            tracker:emit({
                type = "provider",
                operation = "compaction_summary",
                trace_id = context and context.trace_id or nil,
                span_id = span_id,
                aitheron_id = context and context.aitheron_id or nil,
                provider = provider_name,
                model = response.model or model,
                duration_ms = math.max(0, tracker:now_ms() - started),
                outcome = "success",
                finish_reason = response.finish_reason,
                usage = response.usage and copy_value(response.usage)
                    or nil,
                payload = tracker.include_payloads and {
                    messages = Observability.bounded_payload(
                        summary_messages)
                } or nil
            })
        else
            local code = Observability.error_code(
                response, "provider_error")
            tracker:emit({
                type = "provider",
                operation = "compaction_summary",
                trace_id = context and context.trace_id or nil,
                span_id = span_id,
                aitheron_id = context and context.aitheron_id or nil,
                provider = provider_name,
                model = model,
                duration_ms = math.max(0, tracker:now_ms() - started),
                outcome = "error",
                error_code = code
            })
        end
    end
    if not ok then
        return nil, tostring(response)
    end
    local raw_content = response.message and response.message.content
    local content = type(raw_content) == "string" and raw_content
        or Content.text_of(raw_content)
    if not Validation.is_non_empty_string(content) then
        return nil, "summarization provider returned an empty or "
            .. "non-text summary"
    end
    return (content:match("^%s*(.-)%s*$")), nil, response.usage
end

-- Groups history messages into turns. A turn starts at a user message
-- and includes the assistant and tool messages that follow it, so
-- compaction never splits a tool-call/tool-result pair.
local function split_history_turns(history)
    local turns = {}
    for _, message in ipairs(history) do
        if message.role == "user" or #turns == 0 then
            turns[#turns + 1] = {}
        end
        local turn = turns[#turns]
        turn[#turn + 1] = message
    end
    return turns
end

-- Compacts history turns older than keep_recent_turns into the resident
-- summary. Returns an info table for accounting, or nil when there is
-- nothing old enough to compact. Compacted turns leave the in-memory
-- history; a configured SessionStore still holds them, so a reloaded
-- session compacts them again instead of loading a persisted summary.
local function compact_history(
    self, aitheron, provider, counter_state, budget, options, context
)
    local turns = split_history_turns(aitheron.history)
    local keep = aitheron.compaction_keep_recent_turns
    local old_count = #turns - keep
    if old_count <= 0 then
        return nil
    end
    local old_messages = {}
    local recent_messages = {}
    for index, turn in ipairs(turns) do
        local target = index <= old_count and old_messages or recent_messages
        for _, message in ipairs(turn) do
            target[#target + 1] = message
        end
    end

    local previous_summary = aitheron.compacted_summary
    local summary_cap = math.max(1, math.floor(budget / 2))
    local requested = summarization_mode(aitheron)
    local effective = requested
    local fallback = false
    local fallback_error
    local summarization_usage
    local new_summary
    if requested == "off" then
        new_summary = previous_summary
    elseif requested == "deterministic" then
        new_summary = deterministic_summary(
            previous_summary, old_messages, counter_state, summary_cap)
    elseif options and options._aither_transport then
        -- Scheduled executions run the provider on a worker transport;
        -- a synchronous summarization call would block the owner
        -- thread, so degrade to the deterministic summary and record it.
        effective = "deterministic"
        fallback = true
        fallback_error = "provider summarization is not available in "
            .. "scheduled executions"
        new_summary = deterministic_summary(
            previous_summary, old_messages, counter_state, summary_cap)
    else
        local summary, summary_error, summary_usage = provider_summary(
            self, aitheron, provider, previous_summary, old_messages, context)
        summarization_usage = summary_usage
        if summary then
            new_summary = bound_summary_text(
                summary, counter_state, summary_cap)
        else
            effective = "deterministic"
            fallback = true
            fallback_error = collapse_text(tostring(summary_error), 200)
            new_summary = deterministic_summary(
                previous_summary, old_messages, counter_state, summary_cap)
        end
    end
    if new_summary == "" then
        new_summary = nil
    end

    aitheron.compacted_summary = new_summary
    aitheron.history = recent_messages
    return {
        turns_compacted = old_count,
        requested_summarization = requested,
        summarization = effective,
        fallback = fallback,
        fallback_error = fallback_error,
        summarization_usage = summarization_usage
    }
end


-- Long-term memory documents live in the Runtime VectorStore under a
-- metadata namespace equal to the Aitheron session_id. The document ID
-- is a deterministic content hash inside that namespace, so remembering
-- the same fact again upserts the same document instead of duplicating
-- it, in this session or a later one.
local function memory_document_id(session_id, text)
    local fnv = 2166136261
    local djb = 5381
    for index = 1, #text do
        local byte = text:byte(index)
        fnv = ((fnv ~ byte) * 16777619) & 0xffffffff
        djb = ((djb * 33) ~ byte) & 0xffffffff
    end
    return string.format(
        "aither-memory:%s:%08x%08x", session_id, fnv, djb)
end

local MEMORY_FACT_MAX_CHARS = 1000
local MEMORY_BLOCK_MAX_CHARS = 4000

-- Retrieves memory facts relevant to the user message and builds the
-- bounded system block injected after the instructions and summary.
-- The metadata filter is always applied, and results are checked
-- against the namespace again before injection, so a store that
-- ignores its filter still cannot leak another Aitheron's memory.
-- Retrieval failure degrades the turn to no memory block, recorded in
-- stats and an event; it never fails the chat turn and is never silent.
local function retrieve_memory_block(
    self, aitheron, user_message, counter_state, budget, options, context
)
    local query = collapse_text(message_text(user_message))
    if query == "" then
        return nil
    end
    local stats = memory_stats(aitheron)
    stats.retrievals = stats.retrievals + 1
    if options and options._aither_transport then
        -- Scheduled executions run providers on a worker transport; a
        -- synchronous embedding and search would block the owner
        -- thread, so degrade and record it like a retrieval failure.
        stats.retrieval_failures = stats.retrieval_failures + 1
        stats.last_retrieved = 0
        record_context_event(aitheron, {
            type = "memory_retrieval_failed",
            error = "memory retrieval is not available in "
                .. "scheduled executions"
        })
        return nil
    end
    local ok, results = pcall(Retrieval.retrieve, self.retrieval_config, query, {
        limit = aitheron.memory_retrieve_limit,
        filter = {
            aither_memory_namespace = aitheron.session_id,
            aither_memory = true
        }
    }, context)
    if not ok and type(results) == "table"
        and results.kind == "cancelled" then
        -- The caller cancelled the turn; degrading to a memory-less
        -- turn would keep spending on a chat nobody is waiting for.
        error(results, 0)
    end
    if not ok then
        stats.retrieval_failures = stats.retrieval_failures + 1
        stats.last_retrieved = 0
        record_context_event(aitheron, {
            type = "memory_retrieval_failed",
            error = collapse_text(tostring(results), 200)
        })
        return nil
    end

    local facts = {}
    local dropped = 0
    for _, result in ipairs(results) do
        local document = result.document
        local metadata = document.metadata
        if type(metadata) == "table"
            and metadata.aither_memory_namespace == aitheron.session_id
            and metadata.aither_memory == true then
            facts[#facts + 1] = "- "
                .. collapse_text(document.text, MEMORY_FACT_MAX_CHARS)
        else
            dropped = dropped + 1
        end
    end

    -- The block counts against the context budget: cap it at a quarter
    -- of the budget, dropping the least relevant facts first. Without
    -- a budget, a fixed character cap still bounds it.
    local function block_text()
        return table.concat(facts, "\n")
    end
    if budget and budget > 0 then
        local cap = math.max(1, math.floor(budget / 4))
        while #facts > 1 and TokenCounter.message_tokens(counter_state, {
            role = "system",
            content = MEMORY_BLOCK_HEADER .. block_text()
        }) > cap do
            table.remove(facts)
        end
        if #facts == 1 then
            facts[1] = bound_block_text(
                MEMORY_BLOCK_HEADER, facts[1], counter_state, cap)
            if facts[1] == "" then
                facts = {}
            end
        end
    else
        while #facts > 1 and #block_text() > MEMORY_BLOCK_MAX_CHARS do
            table.remove(facts)
        end
    end

    stats.retrieved = stats.retrieved + #facts
    stats.last_retrieved = #facts
    record_context_event(aitheron, {
        type = "memory_retrieval",
        retrieved = #facts,
        dropped = dropped
    })
    if #facts == 0 then
        return nil
    end
    return {
        role = "system",
        content = MEMORY_BLOCK_HEADER .. block_text()
    }
end

-- Assembles the turn messages as a protected prefix (instructions,
-- compacted summary, memory block) plus the body (history and the new
-- user message). Returns the flat list and the two parts so the budget
-- trim can cut the body before touching the prefix.
local function assemble_turn_messages(aitheron, memory_block, user_message)
    local prefix = {}
    if aitheron.instructions ~= "" then
        prefix[#prefix + 1] = {
            role = "system",
            content = aitheron.instructions
        }
    end
    local summary_index
    if aitheron.compacted_summary then
        prefix[#prefix + 1] = summary_block_message(aitheron.compacted_summary)
        summary_index = #prefix
    end
    local memory_index
    if memory_block then
        prefix[#prefix + 1] = memory_block
        memory_index = #prefix
    end
    local body = {}
    for _, previous_message in ipairs(aitheron.history) do
        body[#body + 1] = copy_message(previous_message)
    end
    body[#body + 1] = copy_message(user_message)
    local messages = {}
    for _, message in ipairs(prefix) do
        messages[#messages + 1] = message
    end
    for _, message in ipairs(body) do
        messages[#messages + 1] = message
    end
    return messages, prefix, body, summary_index, memory_index
end

-- Hard budget guarantee after compaction and memory injection: removes
-- the oldest body units first (never the new user message, never
-- splitting a tool pair), then drops the memory block, then the
-- summary block. Only instructions plus the user message can remain
-- over budget, matching the pre-existing trim invariant.
local function trim_assembled_to_budget(
    prefix, body, summary_index, memory_index, budget, counter_state
)
    local function total_tokens()
        local total = TokenCounter.messages_tokens(counter_state, prefix)
        return total + TokenCounter.messages_tokens(counter_state, body)
    end
    while total_tokens() > budget and #body > 1 do
        local end_index = removable_unit_end(body, 1)
        if end_index >= #body then
            end_index = #body - 1
        end
        for index = end_index, 1, -1 do
            table.remove(body, index)
        end
    end
    if total_tokens() > budget and memory_index then
        table.remove(prefix, memory_index)
        if summary_index and summary_index > memory_index then
            summary_index = summary_index - 1
        end
        memory_index = nil
    end
    if total_tokens() > budget and summary_index then
        table.remove(prefix, summary_index)
    end
    local messages = {}
    for _, message in ipairs(prefix) do
        messages[#messages + 1] = message
    end
    for _, message in ipairs(body) do
        messages[#messages + 1] = message
    end
    return messages
end

local function validate_user_message(message)
    if type(message) ~= "table"
        or message.role ~= "user"
        or (type(message.content) ~= "string" and type(message.content) ~= "table") then
        error("Aitheron chat requires a user message with string or structured content", 3)
    end
    return copy_message(message)
end

local function trim_history(history, max_turns)
    local user_messages = 0
    for _, message in ipairs(history) do
        if message.role == "user" then
            user_messages = user_messages + 1
        end
    end
    local drop_turns = user_messages - max_turns
    for _ = 1, drop_turns do
        while #history > 0 and history[1].role ~= "user" do
            table.remove(history, 1)
        end
        table.remove(history, 1)
    end
    while #history > 0 and history[1].role ~= "user" do
        table.remove(history, 1)
    end
end

local function append_history_turn(
    history,
    user_message,
    assistant_message,
    tool_messages,
    max_turns
)
    history[#history + 1] = copy_message(user_message)
    for _, message in ipairs(tool_messages) do
        history[#history + 1] = copy_message(message)
    end
    history[#history + 1] = copy_message(assistant_message)
    trim_history(history, max_turns)
end

function AgentManager:append_history_turn(
    id,
    user_message,
    assistant_message,
    tool_messages
)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    tool_messages = tool_messages or {}
    if not self.session_store then
        -- No store can fail after the append, so commit in place
        -- instead of copying the whole history on every turn. The
        -- appended messages are still copied, so provider or host
        -- mutation of the turn tables cannot reach resident history.
        append_history_turn(
            aitheron.history,
            user_message,
            assistant_message,
            tool_messages,
            self.max_history_turns
        )
        return
    end
    local next_history = {}
    for _, message in ipairs(aitheron.history) do
        next_history[#next_history + 1] = copy_message(message)
    end
    append_history_turn(
        next_history,
        user_message,
        assistant_message,
        tool_messages,
        self.max_history_turns
    )
    if self.session_store then
        local stored, store_error = self.session_store:append_turn(
            aitheron.session_id,
            user_message,
            assistant_message,
            session_store_options(self),
            tool_messages
        )
        if stored == false then
            error("SessionStore append_turn failed: " .. tostring(store_error), 2)
        end
    end
    aitheron.history = next_history
end

local function record_context_usage(self, id, usage, fallback_tokens)
    local aitheron = self.aitherons[id]
    if not aitheron then
        return
    end
    usage = usage or {}
    local prompt_tokens = usage.prompt_tokens or 0
    local completion_tokens = usage.completion_tokens or 0
    local turn_tokens = prompt_tokens + completion_tokens
    if turn_tokens == 0 and usage.total_tokens then
        turn_tokens = usage.total_tokens
    end
    if turn_tokens == 0 then
        turn_tokens = fallback_tokens or 0
    end
    aitheron.context_usage = (aitheron.context_usage or 0) + turn_tokens
    local history = aitheron.context_usage_history or {}
    aitheron.context_usage_history = history
    history[#history + 1] = {
        turn_tokens = turn_tokens,
        prompt_tokens = prompt_tokens,
        completion_tokens = completion_tokens,
        total_usage = aitheron.context_usage
    }
    -- Bounded like every other observability buffer: the cumulative
    -- total above stays exact, only the recent-turn list is capped.
    while #history > 128 do
        table.remove(history, 1)
    end
end

-- Shared turn preparation for chat and agent runs: provider resolution,
-- provider option merging, tool allowlist, history, and context budget
-- trimming behave identically on both paths.
local function prepare_turn(self, id, message, options)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 3)
    end
    if self.active_streams[id] then
        error("Aitheron already has an active chat stream", 3)
    end

    local provider = aitheron.chat_provider or self.chat_provider
    if not provider then
        error("No chat provider is configured", 3)
    end

    local merged_options = options
    if aitheron.provider_options then
        merged_options = {}
        for key, value in pairs(options or {}) do
            merged_options[key] = value
        end
        for key, value in pairs(aitheron.provider_options) do
            merged_options[key] = value
        end
        -- Reserved cancellation keys belong to this call, never to the
        -- resident provider options.
        merged_options._aither_cancel_token =
            options and options._aither_cancel_token or nil
        merged_options._aither_is_cancelled =
            options and options._aither_is_cancelled or nil
        merged_options._aither_transport =
            options and options._aither_transport or nil
    end
    if type(merged_options) == "table"
        and merged_options._aither_is_cancelled == nil
        and Cancellation.predicate(merged_options) ~= nil then
        if merged_options == options then
            local copied = {}
            for key, value in pairs(options) do
                copied[key] = value
            end
            merged_options = copied
        end
        Cancellation.with_predicate(merged_options)
    end

    local allowed_tool_names
    if aitheron.allowed_tools then
        allowed_tool_names = {}
        for _, name in ipairs(aitheron.allowed_tools) do
            allowed_tool_names[name] = true
        end
    end

    local user_message = validate_user_message(message)
    -- One trace per turn: memory retrieval, compaction summarization,
    -- provider calls, tool calls, and agent steps all correlate here.
    local context = {
        aitheron_id = id,
        provider_name = aitheron.provider,
        -- Memory retrieval and compaction run inside this turn, so they
        -- share the chat call cancellation instead of running to
        -- completion after the caller cancelled.
        cancel_token = options and options._aither_cancel_token or nil,
        is_cancelled = Cancellation.predicate(options)
    }
    if self.tool_runtime and self.tool_runtime.observability then
        context.trace_id = self.tool_runtime.observability
            :new_trace(id).trace_id
    end
    local counter_state = new_counter_state(aitheron)
    local context_budget = aitheron.context_budget
    local compaction_enabled = has_flag(aitheron, FLAG_COMPACTION_ENABLED)
    local memory_block
    if has_flag(aitheron, FLAG_MEMORY_ENABLED) then
        memory_block = retrieve_memory_block(
            self, aitheron, user_message, counter_state,
            context_budget, options, context)
    end

    local messages, prefix, body, summary_index, memory_index =
        assemble_turn_messages(aitheron, memory_block, user_message)

    if context_budget and context_budget > 0 then
        local tokens_before = TokenCounter.messages_tokens(
            counter_state, messages)
        local compaction_info
        if compaction_enabled and tokens_before > context_budget then
            compaction_info = compact_history(
                self, aitheron, provider, counter_state,
                context_budget, options, context)
            if compaction_info then
                messages, prefix, body, summary_index, memory_index =
                    assemble_turn_messages(
                        aitheron, memory_block, user_message)
            end
        end
        if TokenCounter.messages_tokens(counter_state, messages)
            > context_budget then
            if compaction_enabled or memory_block
                or aitheron.compacted_summary then
                messages = trim_assembled_to_budget(
                    prefix, body, summary_index, memory_index,
                    context_budget, counter_state)
            else
                -- Without compaction or memory the historical trim
                -- behavior is unchanged.
                messages = trim_context_to_budget(
                    messages, context_budget, counter_state)
            end
        end
        if compaction_info then
            -- The summarization provider call is real spend; account
            -- it in context usage instead of hiding it behind the
            -- compaction savings.
            if compaction_info.summarization_usage then
                record_context_usage(
                    self, id, compaction_info.summarization_usage, 0)
            end
            local tokens_after = TokenCounter.messages_tokens(
                counter_state, messages)
            local tokens_saved = tokens_before - tokens_after
            local stats = compaction_stats(aitheron)
            stats.count = stats.count + 1
            stats.turns_compacted = stats.turns_compacted
                + compaction_info.turns_compacted
            stats.tokens_before = stats.tokens_before + tokens_before
            stats.tokens_after = stats.tokens_after + tokens_after
            stats.tokens_saved = stats.tokens_saved + tokens_saved
            stats.last_tokens_before = tokens_before
            stats.last_tokens_after = tokens_after
            stats.last_tokens_saved = tokens_saved
            if compaction_info.fallback then
                stats.summarization_failures =
                    stats.summarization_failures + 1
            end
            record_context_event(aitheron, {
                type = "compaction",
                summarization = compaction_info.summarization,
                requested_summarization =
                    compaction_info.requested_summarization,
                fallback = compaction_info.fallback,
                fallback_error = compaction_info.fallback_error,
                turns_compacted = compaction_info.turns_compacted,
                tokens_before = tokens_before,
                tokens_after = tokens_after,
                tokens_saved = tokens_saved
            })
        end
    end

    return {
        aitheron = aitheron,
        provider = provider,
        options = merged_options,
        allowed_tool_names = allowed_tool_names,
        messages = messages,
        user_message = user_message,
        counter_state = counter_state,
        context = context
    }
end


---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatResponse
function AgentManager:chat(id, message, options)
    local turn = prepare_turn(self, id, message, options)

    local response
    local tool_messages
    if self.tool_runtime then
        response, tool_messages = ToolLoop.complete_turn(
            self.tool_runtime,
            turn.messages,
            turn.options,
            turn.allowed_tool_names,
            turn.provider,
            turn.context
        )
    else
        response = Chat.complete({
            chat_provider = turn.provider,
            timeout = self.timeout,
            total_timeout = self.total_timeout
        }, turn.messages, turn.options)
        tool_messages = {}
    end

    local usage = response.usage or {}
    local fallback_tokens = 0
    if (usage.prompt_tokens or 0) + (usage.completion_tokens or 0) == 0
        and not usage.total_tokens then
        fallback_tokens = TokenCounter.messages_tokens(
                turn.counter_state, turn.messages)
            + TokenCounter.messages_tokens(
                turn.counter_state, { response.message })
    end
    record_context_usage(self, id, usage, fallback_tokens)

    Cancellation.check(turn.options, turn.context.provider_name or "chat")
    self:append_history_turn(id, turn.user_message, response.message, tool_messages)
    Cancellation.check(turn.options, turn.context.provider_name or "chat", {
        operation = "append_history",
        history_committed = true
    })
    return response
end

---@param id integer
---@param message AitherChatMessage
---@param options table? Agent-loop policy plus chat options.
---@return AitherAgentRunResult
function AgentManager:run_agent(id, message, options)
    local turn = prepare_turn(self, id, message, options)
    if not self.tool_runtime then
        error("Agent runs require the Runtime tool loop", 2)
    end
    local result = ToolLoop.run_agent(
        self.tool_runtime,
        turn.messages,
        turn.options,
        turn.allowed_tool_names,
        turn.provider,
        turn.context
    )
    local fallback_tokens = 0
    if not result.usage then
        fallback_tokens = TokenCounter.messages_tokens(
            turn.counter_state, result.messages)
    end
    record_context_usage(self, id, result.usage, fallback_tokens)
    if result.stop_reason == "completed" then
        Cancellation.check(
            turn.options, turn.context.provider_name or "chat")
        self:append_history_turn(
            id,
            turn.user_message,
            result.response.message,
            result.tool_messages
        )
        Cancellation.check(
            turn.options, turn.context.provider_name or "chat", {
                operation = "append_history",
                history_committed = true
            })
    end
    return result
end

local function create_chat_stream(self, id, message, options, defer_history_commit)
    local turn = prepare_turn(self, id, message, options)

    local source
    if self.tool_runtime then
        source = ToolLoop.open_stream(
            self.tool_runtime,
            turn.messages,
            turn.options,
            turn.allowed_tool_names,
            turn.provider,
            turn.context
        )
    else
        source = Chat.open_stream({
            chat_provider = turn.provider,
            timeout = self.timeout,
            total_timeout = self.total_timeout
        }, turn.messages, turn.options)
    end
    local stream = AgentChatStream.new(
        self,
        id,
        turn.user_message,
        source,
        defer_history_commit,
        function(event)
            -- Mirror the synchronous chat path: provider usage when
            -- present, token-counter fallback otherwise. AgentChatStream
            -- invokes this exactly once, on the terminal event, so a
            -- deferred history commit or repeated terminal reads cannot
            -- record the turn twice.
            local response = event.response or {}
            local usage = response.usage or {}
            local fallback_tokens = 0
            if (usage.prompt_tokens or 0)
                    + (usage.completion_tokens or 0) == 0
                and not usage.total_tokens then
                fallback_tokens = TokenCounter.messages_tokens(
                        turn.counter_state, turn.messages)
                    + TokenCounter.messages_tokens(
                        turn.counter_state, { response.message })
            end
            record_context_usage(self, id, usage, fallback_tokens)
        end
    )
    self.active_streams[id] = stream
    return stream
end

---@param id integer
---@param message AitherChatMessage
---@param options table? Agent-loop policy plus chat options.
---@return AitherChatStream
function AgentManager:agent_stream(id, message, options)
    local turn = prepare_turn(self, id, message, options)
    if not self.tool_runtime then
        error("Agent runs require the Runtime tool loop", 2)
    end
    local source = ToolLoop.open_agent_stream(
        self.tool_runtime,
        turn.messages,
        turn.options,
        turn.allowed_tool_names,
        turn.provider,
        turn.context
    )
    local stream = AgentChatStream.new(
        self,
        id,
        turn.user_message,
        source,
        false,
        function(event)
            local result = event.result or {}
            local fallback_tokens = 0
            if not result.usage and result.messages then
                fallback_tokens = TokenCounter.messages_tokens(
                    turn.counter_state, result.messages)
            end
            record_context_usage(self, id, result.usage, fallback_tokens)
        end
    )
    self.active_streams[id] = stream
    return stream
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function AgentManager:chat_stream(id, message, options)
    return create_chat_stream(self, id, message, options, false)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function AgentManager:chat_stream_deferred(id, message, options)
    return create_chat_stream(self, id, message, options, true)
end

--- Returns a read-only snapshot of this Aitheron's context budget and usage.
--- The returned table is a copy, so callers cannot mutate Runtime state.
---@param id integer
---@return table context_usage { context_budget, context_usage, context_usage_history }
function AgentManager:context_usage(id)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    local counter = aitheron.token_counter
    -- Mark the array fields so an empty history or event list crosses
    -- the native boundary as an array, not an empty object.
    local history = copy_value(aitheron.context_usage_history or {})
    setmetatable(history, { __aither_array = true })
    local events = copy_value(aitheron.context_events or {})
    setmetatable(events, { __aither_array = true })
    -- Expand the flattened internal policy state back into the
    -- normalized public tables, and synthesize zeroed stats for
    -- residents that never allocated them.
    local compaction
    if aitheron.compaction_keep_recent_turns ~= nil then
        compaction = {
            enabled = has_flag(aitheron, FLAG_COMPACTION_ENABLED),
            summarization = summarization_mode(aitheron),
            keep_recent_turns = aitheron.compaction_keep_recent_turns
        }
    end
    local memory
    if aitheron.memory_retrieve_limit ~= nil then
        memory = {
            enabled = has_flag(aitheron, FLAG_MEMORY_ENABLED),
            write_policy = has_flag(aitheron, FLAG_MEMORY_WRITE_EXPLICIT)
                and "explicit" or "off",
            retrieve_limit = aitheron.memory_retrieve_limit
        }
    end
    return {
        context_budget = aitheron.context_budget,
        context_usage = aitheron.context_usage or 0,
        context_usage_history = history,
        compaction = compaction,
        memory = memory,
        compaction_stats = aitheron.compaction_stats
            and copy_value(aitheron.compaction_stats)
            or {
                count = 0,
                turns_compacted = 0,
                tokens_before = 0,
                tokens_after = 0,
                tokens_saved = 0,
                summarization_failures = 0
            },
        memory_stats = aitheron.memory_stats
            and copy_value(aitheron.memory_stats)
            or {
                writes = 0,
                retrievals = 0,
                retrieved = 0,
                retrieval_failures = 0,
                last_retrieved = 0
            },
        context_events = events,
        usage = self.tool_runtime
            and self.tool_runtime.observability
            and self.tool_runtime.observability:aitheron_snapshot(id)
            or nil,
        token_counter = counter and {
            kind = counter.kind,
            name = counter.name,
            bytes_per_token = counter.bytes_per_token
        } or nil,
        token_counter_errors = aitheron.token_counter_errors or 0,
        token_counter_last_error = aitheron.token_counter_last_error
    }
end

--- The chat provider instance this Aitheron resolved at creation, or
--- the Runtime-level default, plus the declared name when it selected
--- a named provider. Used by the scheduler path, which must check
--- worker-transport support on the provider that will actually run.
---@param id integer
---@return AitherChatModel? provider
---@return string? name
function AgentManager:provider_for(id)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    return aitheron.chat_provider or self.chat_provider, aitheron.provider
end


--- Explicitly writes one long-term memory fact for this Aitheron.
-- This is the only way memory is written: chat turns are never
-- remembered silently. Returns the deterministic document ID.
-- Indexing failures propagate as structured retrieval errors.
---@param id integer
---@param text string
---@return string document_id
function AgentManager:remember(id, text, cancellation)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    if not has_flag(aitheron, FLAG_MEMORY_ENABLED) then
        error("Aitheron long-term memory is not enabled for this Aitheron", 2)
    end
    if not has_flag(aitheron, FLAG_MEMORY_WRITE_EXPLICIT) then
        error("Aitheron memory write_policy is \"off\"; "
            .. "explicit memory writes are refused", 2)
    end
    if not Validation.is_non_empty_string(text) then
        error("Aitheron memory text must be a non-empty string", 2)
    end
    local document_id = memory_document_id(aitheron.session_id, text)
    local context = {
        aitheron_id = id,
        -- Memory facts carry reserved aither_memory metadata that
        -- caller indexing input may not set.
        allow_reserved_metadata = true,
        cancel_token = cancellation and cancellation.cancel_token or nil,
        is_cancelled = cancellation and cancellation.is_cancelled or nil
    }
    if self.tool_runtime and self.tool_runtime.observability then
        context.trace_id = self.tool_runtime.observability
            :new_trace(id).trace_id
    end
    Retrieval.index_documents(self.retrieval_config, {
        {
            id = document_id,
            text = text,
            metadata = {
                aither_memory_namespace = aitheron.session_id,
                aither_memory = true
            }
        }
    }, nil, context)
    local stats = memory_stats(aitheron)
    stats.writes = stats.writes + 1
    record_context_event(aitheron, {
        type = "memory_write",
        document_id = document_id
    })
    return document_id
end

---@param id integer
function AgentManager:clear_history(id)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    if self.active_streams[id] then
        error("Cannot clear Aitheron history while a chat stream is active", 2)
    end
    if self.session_store then
        local cleared, store_error = self.session_store:clear(
            aitheron.session_id,
            session_store_options(self)
        )
        if cleared == false then
            error("SessionStore clear failed: " .. tostring(store_error), 2)
        end
    end
    aitheron.history = {}
    -- The summary is derived from the cleared history; long-term
    -- memory facts are explicit host writes and are not cleared here.
    aitheron.compacted_summary = nil
end

---@param session_id string
function AgentManager:delete_session(session_id)
    if not self.session_store then
        error("Aitheron session deletion requires a configured session_store", 2)
    end
    if not Validation.is_non_empty_string(session_id) then
        error("Aitheron session_id must be a non-empty string", 2)
    end
    if self.active_session_ids[session_id] then
        error("Cannot delete an active Aitheron session", 2)
    end
    local deleted, store_error = self.session_store:delete(
        session_id,
        session_store_options(self)
    )
    if deleted == false then
        error("SessionStore delete failed: " .. tostring(store_error), 2)
    end
end

---@param id integer
---@return boolean
function AgentManager:is_active(id)
    return self.aitherons[id] ~= nil
end

---@param id integer
function AgentManager:destroy(id)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    local stream = self.active_streams[id]
    if stream then
        stream:close()
    end
    self.aitherons[id] = nil
    if self.session_store and aitheron.session_id then
        self.active_session_ids[aitheron.session_id] = nil
    end
    self.active_count = self.active_count - 1
end

---@return string?
function AgentManager:destroy_all()
    local errors = {}
    for _, stream in pairs(self.active_streams) do
        local ok, err = pcall(stream.close, stream)
        if not ok then
            errors[#errors + 1] = tostring(err)
        end
    end
    self.active_streams = {}
    self.aitherons = {}
    self.active_session_ids = {}
    self.active_count = 0
    if #errors > 0 then
        return "Aitheron stream close failed: " .. table.concat(errors, "; ")
    end
end

return Agents
