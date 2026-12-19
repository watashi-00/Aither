--- Structured observability events, usage aggregation, and cost estimation.
--
-- The Runtime emits one flat, JSON-compatible event per completed span:
-- provider calls, tool calls, retrieval, embeddings, agent steps, and
-- agent runs. Events carry trace and span correlation, duration, outcome,
-- provider and model identity, and provider-reported token usage when the
-- provider supplied it. Prompts, tool arguments, and tool results are
-- never included unless the host explicitly enables payload capture, and
-- even then every payload is copied under hard size caps.
--
-- Cost is estimated only from a host-supplied price table. The Runtime
-- ships no provider pricing: without a table, or without a matching price
-- for a call, the cost field is absent rather than zero.
--
-- Aggregation state is bounded by construction. The event buffer is the
-- bounded drain, provider/model and Aitheron breakdowns keep a fixed
-- maximum number of entries plus one overflow entry, and payload capture
-- is capped per event. Emitting an event never raises: an observability
-- failure must not fail the turn that produced the event.

local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")

local Observability = {}
Observability.__index = Observability

local MAX_PROVIDER_MODELS = 128
local MAX_AITHERONS = 1024
local MAX_PAYLOAD_STRING_BYTES = 512
local MAX_PAYLOAD_ITEMS = 16
local MAX_PAYLOAD_DEPTH = 4
local MAX_PAYLOAD_KEYS = 32

local LEAF_TYPES = {
    provider = true,
    tool = true,
    retrieval = true,
    embedding = true
}

local function new_totals()
    return {
        provider_calls = 0,
        tool_calls = 0,
        retrieval_calls = 0,
        embedding_calls = 0,
        agent_runs = 0,
        agent_steps = 0,
        retries = 0,
        errors = 0,
        duration_ms = 0,
        prompt_tokens = 0,
        completion_tokens = 0,
        total_tokens = 0,
        usage_calls = 0,
        unreported_usage_calls = 0,
        priced_calls = 0,
        unpriced_calls = 0,
        cost_amount = 0
    }
end

local function copy_totals(totals, currency)
    local copy = {}
    for key, value in pairs(totals) do
        if key ~= "cost_amount" then
            copy[key] = value
        end
    end
    if totals.priced_calls > 0 then
        copy.cost = {
            amount = totals.cost_amount,
            currency = currency
        }
    end
    return copy
end

-- Sensitive content never enters an event payload, even when the host
-- opted in to bounded payloads: inline media data, reasoning text, and
-- opaque provider state (signatures, encrypted reasoning) are replaced
-- with a marker while part type and media type stay visible.
local SENSITIVE_KEYS = {
    provider_state = true,
    signature = true,
    encrypted_content = true,
    redacted_data = true
}

local function is_sensitive_entry(table_value, key)
    if SENSITIVE_KEYS[key] then
        return true
    end
    if type(table_value) == "table" then
        if key == "data"
            and (table_value.type == "image"
                or table_value.type == "audio") then
            return true
        end
        if key == "text" and table_value.type == "reasoning" then
            return true
        end
    end
    return false
end

--- Bounded deep copy for opt-in payload capture. Strings are truncated,
--- arrays and objects keep a fixed maximum number of entries, nesting is
--- depth-capped, and cycles or non-JSON values become marker strings, so
--- a captured payload has a hard size ceiling regardless of input.
local function bounded_payload(value, depth, seen)
    depth = depth or 0
    local value_type = type(value)
    if value_type == "string" then
        if #value > MAX_PAYLOAD_STRING_BYTES then
            return value:sub(1, MAX_PAYLOAD_STRING_BYTES) .. "..."
        end
        return value
    end
    if value_type == "number" then
        if Validation.is_finite_number(value) then
            return value
        end
        return "<non-finite number>"
    end
    if value_type == "boolean" or value == nil then
        return value
    end
    if value_type ~= "table" then
        return "<" .. value_type .. ">"
    end
    if depth >= MAX_PAYLOAD_DEPTH then
        return "<truncated>"
    end
    seen = seen or {}
    if seen[value] then
        return "<cycle>"
    end
    seen[value] = true
    local copy = {}
    local count = 0
    for key, item in pairs(value) do
        count = count + 1
        if count > MAX_PAYLOAD_KEYS then
            copy._aither_truncated = true
            break
        end
        if type(key) == "number" then
            if key >= 1 and key <= MAX_PAYLOAD_ITEMS
                and Validation.is_positive_integer(key) then
                copy[key] = bounded_payload(item, depth + 1, seen)
            end
        elseif type(key) == "string" then
            if is_sensitive_entry(value, key) then
                copy[key:sub(1, 128)] = "<redacted>"
            else
                copy[key:sub(1, 128)] =
                    bounded_payload(item, depth + 1, seen)
            end
        end
    end
    seen[value] = nil
    return copy
end

Observability.bounded_payload = bounded_payload

--- Stable error category for an event. Structured Runtime errors keep
--- their kind, coded message prefixes keep their code, and anything else
--- falls back to the caller-provided category. Error messages themselves
--- are never exported, so provider payloads cannot leak through them.
function Observability.error_code(err, fallback)
    if Errors.is(err) then
        return err.kind or fallback or "error"
    end
    if type(err) == "table" then
        if Validation.is_non_empty_string(err.code) then
            return err.code
        end
        if Validation.is_non_empty_string(err.kind) then
            return err.kind
        end
    end
    local message = tostring(err)
    local code = message:match("^.-:%d+: ([%w_]+):")
        or message:match("^([%w_]+):")
    if code then
        return code
    end
    local lowered = message:lower()
    if lowered:find("cancel", 1, true) then
        return "cancelled"
    end
    if lowered:find("timeout", 1, true)
        or lowered:find("timed out", 1, true)
        or lowered:find("deadline", 1, true) then
        return "timeout"
    end
    return fallback or "error"
end

--- Provider and model identity for an event. The provider name comes from
--- the instance the factory stamped, a declared named provider, or the
--- host's own provider_name field; it is never guessed from the model.
function Observability.provider_identity(provider, declared_name)
    local name = declared_name
    if not Validation.is_non_empty_string(name)
        and type(provider) == "table" then
        name = provider.provider_name or provider.name
    end
    if not Validation.is_non_empty_string(name) then
        name = "unknown"
    end
    local model = type(provider) == "table" and provider.model or nil
    if not Validation.is_non_empty_string(model) then
        model = "unknown"
    end
    return name, model
end

---@param config table? Normalized observability configuration.
---@param drain table Bounded event drain receiving every emitted event.
---@param clock fun(): integer Monotonic millisecond clock.
function Observability.new(config, drain, clock)
    config = config or {}
    local self = setmetatable({}, Observability)
    self.enabled = config.enabled ~= false
    self.include_payloads = config.include_payloads == true
    self.drain = drain
    self.clock = clock
    self.sequence = 0
    self.trace_sequence = 0
    self.span_sequence = 0
    self.totals = new_totals()
    self.by_provider_model = {}
    self.provider_model_count = 0
    self.by_aitheron = {}
    self.aitheron_count = 0
    self.prices = nil
    self.currency = nil
    if config.prices then
        self.currency = config.prices.currency
        self.prices = {}
        for _, entry in ipairs(config.prices.models or {}) do
            local key = (entry.provider or "") .. "\0" .. entry.model
            self.prices[key] = entry
        end
    end
    return self
end

function Observability:now_ms()
    local ok, value = pcall(self.clock)
    if ok and Validation.is_finite_number(value) then
        return math.floor(value)
    end
    return math.floor(os.clock() * 1000)
end

--- Start a trace context. The context is a plain table threaded through
--- one top-level operation so every span it produces correlates.
function Observability:new_trace(aitheron_id)
    self.trace_sequence = self.trace_sequence + 1
    return {
        trace_id = "trace-" .. self.trace_sequence,
        aitheron_id = aitheron_id
    }
end

function Observability:new_span_id()
    self.span_sequence = self.span_sequence + 1
    return "span-" .. self.span_sequence
end

local function price_for(self, provider, model)
    if not self.prices then
        return nil
    end
    return self.prices[(provider or "") .. "\0" .. (model or "")]
        or self.prices["\0" .. (model or "")]
end

local function apply_event(totals, event, cost_amount)
    if event.type == "provider" then
        totals.provider_calls = totals.provider_calls + 1
    elseif event.type == "tool" then
        totals.tool_calls = totals.tool_calls + 1
    elseif event.type == "retrieval" then
        totals.retrieval_calls = totals.retrieval_calls + 1
    elseif event.type == "embedding" then
        totals.embedding_calls = totals.embedding_calls + 1
    elseif event.type == "agent_run" then
        totals.agent_runs = totals.agent_runs + 1
    elseif event.type == "agent_step" then
        totals.agent_steps = totals.agent_steps + 1
    elseif event.type == "retry" then
        totals.retries = totals.retries + 1
    end
    if event.outcome ~= nil and event.outcome ~= "success" then
        totals.errors = totals.errors + 1
    end
    if LEAF_TYPES[event.type] and event.duration_ms then
        totals.duration_ms = totals.duration_ms + event.duration_ms
    end
    if event.type == "provider" then
        local usage = event.usage
        if usage then
            totals.usage_calls = totals.usage_calls + 1
            local prompt = usage.prompt_tokens or 0
            local completion = usage.completion_tokens or 0
            totals.prompt_tokens = totals.prompt_tokens + prompt
            totals.completion_tokens = totals.completion_tokens + completion
            totals.total_tokens = totals.total_tokens
                + (usage.total_tokens or (prompt + completion))
            if cost_amount ~= nil then
                totals.priced_calls = totals.priced_calls + 1
                totals.cost_amount = totals.cost_amount + cost_amount
            else
                totals.unpriced_calls = totals.unpriced_calls + 1
            end
        else
            totals.unreported_usage_calls =
                totals.unreported_usage_calls + 1
        end
    end
end

local function provider_model_entry(self, provider, model)
    local key = (provider or "unknown") .. "\0" .. (model or "unknown")
    local entry = self.by_provider_model[key]
    if entry then
        return entry
    end
    if self.provider_model_count >= MAX_PROVIDER_MODELS - 1 then
        local overflow = self.by_provider_model["other\0other"]
        if not overflow then
            overflow = {
                provider = "other",
                model = "other",
                overflow = true,
                totals = new_totals()
            }
            self.by_provider_model["other\0other"] = overflow
            self.provider_model_count = self.provider_model_count + 1
        end
        return overflow
    end
    entry = {
        provider = provider or "unknown",
        model = model or "unknown",
        totals = new_totals()
    }
    self.by_provider_model[key] = entry
    self.provider_model_count = self.provider_model_count + 1
    return entry
end

local function aitheron_entry(self, aitheron_id)
    local entry = self.by_aitheron[aitheron_id]
    if entry then
        return entry
    end
    if self.aitheron_count >= MAX_AITHERONS - 1 then
        local overflow = self.by_aitheron[0]
        if not overflow then
            overflow = { overflow = true, totals = new_totals() }
            self.by_aitheron[0] = overflow
            self.aitheron_count = self.aitheron_count + 1
        end
        return overflow
    end
    entry = { aitheron_id = aitheron_id, totals = new_totals() }
    self.by_aitheron[aitheron_id] = entry
    self.aitheron_count = self.aitheron_count + 1
    return entry
end

local function emit(self, event)
    self.sequence = self.sequence + 1
    event.sequence = self.sequence
    event.timestamp = os.time()
    if not event.span_id then
        event.span_id = self:new_span_id()
    end
    if not event.id then
        event.id = event.span_id
    end
    if event.duration_ms ~= nil then
        event.duration_ms = math.max(0, math.floor(event.duration_ms))
    end
    local cost_amount
    if event.type == "provider" and event.usage then
        local price = price_for(self, event.provider, event.model)
        -- A total-only usage report cannot be split into prompt and
        -- completion prices, so it stays unpriced instead of guessing.
        if price and (event.usage.prompt_tokens ~= nil
            or event.usage.completion_tokens ~= nil) then
            cost_amount = ((event.usage.prompt_tokens or 0)
                    * price.prompt_per_million
                + (event.usage.completion_tokens or 0)
                    * price.completion_per_million) / 1000000
            event.cost = {
                amount = cost_amount,
                currency = self.currency
            }
        end
    end
    apply_event(self.totals, event, cost_amount)
    if event.type == "provider" or event.type == "embedding" then
        local entry = provider_model_entry(
            self, event.provider, event.model)
        apply_event(entry.totals, event, cost_amount)
    end
    if event.aitheron_id ~= nil then
        local entry = aitheron_entry(self, event.aitheron_id)
        apply_event(entry.totals, event, cost_amount)
    end
    self.drain:push(event)
end

--- Emit one structured event. Never raises: aggregation and callback
--- failures are contained so observability cannot fail a turn.
function Observability:emit(event)
    if not self.enabled or type(event) ~= "table" then
        return
    end
    pcall(emit, self, event)
end

local function entry_snapshot(entry, currency)
    local snapshot = copy_totals(entry.totals, currency)
    snapshot.provider = entry.provider
    snapshot.model = entry.model
    snapshot.aitheron_id = entry.aitheron_id
    snapshot.overflow = entry.overflow
    return snapshot
end

--- Aggregated usage snapshot: Runtime totals, a bounded provider/model
--- breakdown, and a bounded per-Aitheron breakdown. Cost objects appear
--- only where at least one call was priced from the host price table.
function Observability:snapshot()
    local by_provider_model = {}
    for _, entry in pairs(self.by_provider_model) do
        by_provider_model[#by_provider_model + 1] =
            entry_snapshot(entry, self.currency)
    end
    table.sort(by_provider_model, function(left, right)
        if left.provider ~= right.provider then
            return left.provider < right.provider
        end
        return left.model < right.model
    end)
    setmetatable(by_provider_model, { __aither_array = true })

    local by_aitheron = {}
    for _, entry in pairs(self.by_aitheron) do
        by_aitheron[#by_aitheron + 1] =
            entry_snapshot(entry, self.currency)
    end
    table.sort(by_aitheron, function(left, right)
        return (left.aitheron_id or math.huge)
            < (right.aitheron_id or math.huge)
    end)
    setmetatable(by_aitheron, { __aither_array = true })

    return {
        enabled = self.enabled,
        include_payloads = self.include_payloads,
        pricing_configured = self.prices ~= nil,
        currency = self.currency,
        totals = copy_totals(self.totals, self.currency),
        by_provider_model = by_provider_model,
        by_aitheron = by_aitheron,
        buffered_events = self.drain:size(),
        dropped_events = self.drain.dropped_total or 0,
        callback_errors = self.drain.callback_error_count or 0
    }
end

--- Usage totals for one Aitheron, or a zeroed entry when it has made no
--- observed calls. Overflowed Aitherons report the shared overflow entry
--- flagged as such instead of a fabricated per-Aitheron total.
function Observability:aitheron_snapshot(aitheron_id)
    local entry = self.by_aitheron[aitheron_id]
    if entry then
        return entry_snapshot(entry, self.currency)
    end
    if self.by_aitheron[0] then
        return entry_snapshot(self.by_aitheron[0], self.currency)
    end
    local snapshot = copy_totals(new_totals(), self.currency)
    snapshot.aitheron_id = aitheron_id
    return snapshot
end

return Observability
