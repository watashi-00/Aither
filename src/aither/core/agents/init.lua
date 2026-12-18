local Chat = require("aither.core.chat")
local Retrieval = require("aither.core.retrieval")
local ToolLoop = require("aither.core.chat.tool_loop")
local AgentChatStream = require("aither.core.agents.chat_stream")
local TokenCounter = require("aither.core.agents.token_counter")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")

local Agents = {}
local AgentManager = {}
AgentManager.__index = AgentManager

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
---@field compaction AitheronCompactionConfig? Normalized compaction config, when declared.
---@field memory AitheronMemoryConfig? Normalized memory config, when declared.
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
-- and create_batch so the two paths cannot drift apart.
local function build_aitheron(
    config, history, named_provider, token_counter, compaction, memory
)
    return {
        name = config.name,
        instructions = config.instructions or "",
        history = history,
        session_id = config.session_id,
        provider = config.provider,
        chat_provider = named_provider,
        provider_options = config.provider_options,
        allowed_tools = config.tools,
        context_budget = config.context_budget,
        token_counter = token_counter,
        token_counter_errors = 0,
        context_usage = 0,
        context_usage_history = {},
        compaction = compaction,
        memory = memory,
        compacted_summary = nil,
        compaction_stats = {
            count = 0,
            turns_compacted = 0,
            tokens_before = 0,
            tokens_after = 0,
            tokens_saved = 0,
            summarization_failures = 0
        },
        memory_stats = {
            writes = 0,
            retrievals = 0,
            retrieved = 0,
            retrieval_failures = 0,
            last_retrieved = 0
        },
        context_events = {}
    }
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
    if type(configs) ~= "table" then
        error("create_batch requires a table of configs", 2)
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
        if self.active_count + index - 1 > self.max_resident_aitherons then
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

local function prepare_messages(agent, message)
    if type(message) ~= "table"
        or message.role ~= "user"
        or (type(message.content) ~= "string" and type(message.content) ~= "table") then
        error("Aitheron chat requires a user message with string or structured content", 3)
    end

    local messages = {}
    if agent.instructions ~= "" then
        messages[#messages + 1] = {
            role = "system",
            content = agent.instructions
        }
    end
    for _, previous_message in ipairs(agent.history) do
        messages[#messages + 1] = copy_message(previous_message)
    end
    local user_message = copy_message(message)
    messages[#messages + 1] = copy_message(user_message)
    return messages, user_message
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
    end

    local allowed_tool_names
    if aitheron.allowed_tools then
        allowed_tool_names = {}
        for _, name in ipairs(aitheron.allowed_tools) do
            allowed_tool_names[name] = true
        end
    end

    local messages, user_message = prepare_messages(aitheron, message)

    local counter_state = new_counter_state(aitheron)
    local context_budget = aitheron.context_budget
    if context_budget and context_budget > 0 then
        messages = trim_context_to_budget(messages, context_budget, counter_state)
    end

    return {
        aitheron = aitheron,
        provider = provider,
        options = merged_options,
        allowed_tool_names = allowed_tool_names,
        messages = messages,
        user_message = user_message,
        counter_state = counter_state
    }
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
    table.insert(aitheron.context_usage_history or {}, {
        turn_tokens = turn_tokens,
        prompt_tokens = prompt_tokens,
        completion_tokens = completion_tokens,
        total_usage = aitheron.context_usage
    })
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
            turn.provider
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

    self:append_history_turn(id, turn.user_message, response.message, tool_messages)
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
        turn.provider
    )
    local fallback_tokens = 0
    if not result.usage then
        fallback_tokens = TokenCounter.messages_tokens(
            turn.counter_state, result.messages)
    end
    record_context_usage(self, id, result.usage, fallback_tokens)
    if result.stop_reason == "completed" then
        self:append_history_turn(
            id,
            turn.user_message,
            result.response.message,
            result.tool_messages
        )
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
            turn.provider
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
        defer_history_commit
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
        turn.provider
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
    return {
        context_budget = aitheron.context_budget,
        context_usage = aitheron.context_usage,
        context_usage_history = copy_value(aitheron.context_usage_history or {}),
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
