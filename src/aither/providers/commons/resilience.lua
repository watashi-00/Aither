local Cancellation = require("aither.transport.cancellation")
local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")

--- Provider resilience wrapper: ordered fallback, bounded retry with jitter,
--- per-provider circuit breaker, and per-provider token-bucket rate limit.
---
--- The wrapper is created by the provider factory when a chat or embedding
--- provider configuration declares `resilience`, `fallbacks`, or a
--- per-provider `timeout`. Without those options the factory returns the
--- provider unchanged, so existing configurations keep their exact behavior.
---
--- Semantics:
--- - Fallback happens only after a retryable failure, an open circuit, or a
---   local rate-limit rejection. Non-retryable failures surface immediately.
--- - Streaming falls back only before the first event. Once a delta has been
---   delivered, a later failure is reported from that provider.
--- - The circuit breaker counts retryable failures per attempt. A success
---   closes it and resets the consecutive-failure count.
--- - The rate limiter consumes one token per attempt and fails fast with a
---   retryable `rate_limited` error instead of blocking the owner thread.
--- - A structured final error keeps its kind/status/message and gains
---   `provider`, `attempt_count`, and an `attempts` history.
local Resilience = {}
Resilience.__index = Resilience

local MAX_FALLBACKS = 8
local MAX_RETRY_ATTEMPTS = 10

local function fail(message)
    error(message, 3)
end

local function validate_table(value, label, allowed)
    if type(value) ~= "table" then
        fail(label .. " must be a table")
    end
    for key in pairs(value) do
        if not allowed[key] then
            fail(label .. " contains an unsupported option: " .. tostring(key))
        end
    end
    return value
end

local function positive_number(value, label)
    if not Validation.is_finite_positive_number(value) then
        fail(label .. " must be a finite positive number")
    end
    return value
end

local function positive_integer(value, label, maximum)
    if not Validation.is_positive_integer(value)
        or (maximum ~= nil and value > maximum) then
        fail(label .. " must be a positive integer"
            .. (maximum and (" no greater than " .. maximum) or ""))
    end
    return value
end

local function validate_retry(value, label)
    if value == nil then
        return nil
    end
    validate_table(value, label, {
        max_attempts = true,
        base_delay = true,
        max_delay = true,
        jitter = true
    })
    local retry = {
        max_attempts = 3,
        base_delay = 1,
        max_delay = 30,
        jitter = 0.2
    }
    if value.max_attempts ~= nil then
        retry.max_attempts = positive_integer(
            value.max_attempts,
            label .. ".max_attempts",
            MAX_RETRY_ATTEMPTS
        )
    end
    if value.base_delay ~= nil then
        retry.base_delay = positive_number(
            value.base_delay,
            label .. ".base_delay"
        )
    end
    if value.max_delay ~= nil then
        retry.max_delay = positive_number(
            value.max_delay,
            label .. ".max_delay"
        )
    end
    if retry.max_delay < retry.base_delay then
        fail(label .. ".max_delay must be no less than base_delay")
    end
    if value.jitter ~= nil then
        if not Validation.is_finite_number(value.jitter)
            or value.jitter < 0
            or value.jitter > 1 then
            fail(label .. ".jitter must be a number from 0 to 1")
        end
        retry.jitter = value.jitter
    end
    return retry
end

local function validate_circuit_breaker(value, label)
    if value == nil then
        return nil
    end
    validate_table(value, label, {
        failure_threshold = true,
        reset_timeout = true,
        half_open_max_calls = true
    })
    local breaker = {
        failure_threshold = 5,
        reset_timeout = 30,
        half_open_max_calls = 1
    }
    if value.failure_threshold ~= nil then
        breaker.failure_threshold = positive_integer(
            value.failure_threshold,
            label .. ".failure_threshold",
            1000
        )
    end
    if value.reset_timeout ~= nil then
        breaker.reset_timeout = positive_number(
            value.reset_timeout,
            label .. ".reset_timeout"
        )
    end
    if value.half_open_max_calls ~= nil then
        breaker.half_open_max_calls = positive_integer(
            value.half_open_max_calls,
            label .. ".half_open_max_calls",
            1000
        )
    end
    return breaker
end

local function validate_rate_limit(value, label)
    if value == nil then
        return nil
    end
    validate_table(value, label, {
        requests_per_second = true,
        burst = true
    })
    if value.requests_per_second == nil then
        fail(label .. ".requests_per_second is required")
    end
    local rate_limit = {
        requests_per_second = positive_number(
            value.requests_per_second,
            label .. ".requests_per_second"
        )
    }
    if value.burst ~= nil then
        rate_limit.burst = positive_integer(
            value.burst,
            label .. ".burst",
            1000000
        )
    else
        rate_limit.burst = math.max(
            1,
            math.ceil(rate_limit.requests_per_second)
        )
    end
    return rate_limit
end

--- Validate and normalize a provider `resilience` configuration table.
---@param value table? Raw resilience configuration.
---@param capability string Provider capability (`chat` or `embedding`).
---@return table? normalized Normalized policy, or nil when not configured.
function Resilience.validate(value, capability)
    if value == nil then
        return nil
    end
    local label = capability .. " provider resilience"
    validate_table(value, label, {
        retry = true,
        circuit_breaker = true,
        rate_limit = true
    })
    local normalized = {
        retry = validate_retry(value.retry, label .. ".retry"),
        circuit_breaker = validate_circuit_breaker(
            value.circuit_breaker,
            label .. ".circuit_breaker"
        ),
        rate_limit = validate_rate_limit(
            value.rate_limit,
            label .. ".rate_limit"
        )
    }
    if normalized.retry == nil
        and normalized.circuit_breaker == nil
        and normalized.rate_limit == nil then
        fail(label .. " must configure retry, circuit_breaker, or rate_limit")
    end
    return normalized
end

Resilience.MAX_FALLBACKS = MAX_FALLBACKS

local function copy_options(options)
    local copied = {}
    for key, value in pairs(options or {}) do
        copied[key] = value
    end
    return copied
end

local function is_retryable(failure)
    return Errors.is(failure) and failure.retryable == true
end

local function error_record(entry, attempts, outcome, failure)
    local record = {
        provider = entry.name,
        model = entry.provider.model,
        attempts = attempts,
        outcome = outcome
    }
    if Errors.is(failure) then
        record.kind = failure.kind
        record.status = failure.status
        record.retryable = failure.retryable == true
        record.message = tostring(failure.message or failure.kind)
    else
        record.kind = "provider"
        record.retryable = false
        record.message = tostring(failure)
    end
    return record
end

local function enrich_error(failure, entry, history, attempt_count)
    if not Errors.is(failure) then
        return failure
    end
    local fields = {}
    for key, value in pairs(failure) do
        if key ~= "_aither_error" and key ~= "kind" then
            fields[key] = value
        end
    end
    fields.provider = entry.name
    fields.attempt_count = attempt_count
    fields.attempts = history
    return Errors.new(failure.kind or "provider", fields)
end

local function all_entries(entries, predicate)
    for _, entry in ipairs(entries) do
        if not predicate(entry.provider) then
            return false
        end
    end
    return true
end

local function boolean_intersection(entries, field)
    local saw_unknown = false
    for _, entry in ipairs(entries) do
        if entry.provider[field] == false then
            return false
        elseif entry.provider[field] ~= true then
            saw_unknown = true
        end
    end
    if saw_unknown then
        return nil
    end
    return true
end

local function table_intersection(entries, field, empty_when_missing)
    local intersection = nil
    for _, entry in ipairs(entries) do
        local value = entry.provider[field]
        if type(value) ~= "table" or next(value) == nil then
            return empty_when_missing and {} or nil
        end
        if intersection == nil then
            intersection = {}
            for key, enabled in pairs(value) do
                if enabled == true then
                    intersection[key] = true
                end
            end
        else
            for key in pairs(intersection) do
                if value[key] ~= true then
                    intersection[key] = nil
                end
            end
        end
    end
    return intersection
end

local function supported_set_intersection(entries, field)
    local intersection = nil
    for _, entry in ipairs(entries) do
        local value = entry.provider[field]
        if type(value) == "table" then
            if intersection == nil then
                intersection = {}
                for key, enabled in pairs(value) do
                    if enabled == true then
                        intersection[key] = true
                    end
                end
            else
                for key in pairs(intersection) do
                    if value[key] ~= true then
                        intersection[key] = nil
                    end
                end
            end
        end
    end
    return intersection
end

-- Top-level options union across the chain: each attempt must receive its
-- own provider's declared options at the top level, so placement cannot be
-- the intersection. A key one provider wants nested and another wants at
-- the top level resolves to the top level, where bundled providers read
-- their declared options and ignore foreign ones.
local function top_level_union(entries)
    local union = nil
    for _, entry in ipairs(entries) do
        local value = entry.provider.top_level_options
        if type(value) == "table" then
            union = union or {}
            for key, enabled in pairs(value) do
                if enabled == true then
                    union[key] = true
                end
            end
        end
    end
    return union
end

local function default_clock(entries)
    local transport = entries[1].provider.transport
    if type(transport) == "table"
        and type(transport.monotonic_ms) == "function" then
        return function()
            return transport.monotonic_ms()
        end
    end
    return function()
        return require("aither.transport.native").monotonic_ms()
    end
end

local function default_sleep(entries, clock)
    local transport = entries[1].provider.transport
    if type(transport) == "table"
        and type(transport.sleep_ms) == "function" then
        return function(milliseconds)
            transport.sleep_ms(milliseconds)
        end
    end
    return function(milliseconds)
        if milliseconds <= 0 then
            return
        end
        local ok, native = pcall(require, "aither.transport.native")
        if ok and type(native.sleep_ms) == "function" then
            native.sleep_ms(milliseconds)
            return
        end
        local deadline = clock() + milliseconds
        while clock() < deadline do
        end
    end
end

---@class ResilienceEntry
---@field name string Configured provider name.
---@field provider table Instantiated provider.
---@field timeout number? Per-provider attempt budget in seconds.
---@field resilience table? Normalized resilience policy.

--- Wrap one or more instantiated providers in fallback order.
---@param entries ResilienceEntry[]
---@param capability string
---@param dependencies table? Test clock/sleep/random overrides.
---@return table provider Provider-compatible wrapper.
function Resilience.wrap(entries, capability, dependencies)
    if type(entries) ~= "table" or #entries == 0 then
        fail("Resilience wrapper requires at least one provider")
    end
    dependencies = dependencies or {}
    local clock = dependencies.clock or default_clock(entries)
    local wrapper = {
        capability = capability,
        entries = {},
        model = entries[1].provider.model,
        base_url = entries[1].provider.base_url,
        provider_name = entries[1].name,
        clock = clock,
        sleep = dependencies.sleep or default_sleep(entries, clock),
        random = dependencies.random or math.random,
        supports_worker_transport = all_entries(entries, function(provider)
            return provider.supports_worker_transport == true
        end),
        supports_tools = boolean_intersection(entries, "supports_tools"),
        supports_structured_output = boolean_intersection(
            entries,
            "supports_structured_output"
        ),
        supported_chat_options = supported_set_intersection(
            entries, "supported_chat_options"),
        supported_content_types = supported_set_intersection(
            entries, "supported_content_types"),
        top_level_options = top_level_union(entries),
        service_option_allowlist = table_intersection(
            entries,
            "service_option_allowlist",
            true
        )
    }
    for index, configured in ipairs(entries) do
        local policy = configured.resilience or {}
        wrapper.entries[index] = {
            name = configured.name,
            provider = configured.provider,
            timeout = configured.timeout,
            retry = policy.retry,
            circuit_breaker = policy.circuit_breaker,
            rate_limit = policy.rate_limit,
            consecutive_failures = 0,
            circuit_state = "closed",
            opened_at_ms = nil,
            half_open_in_flight = 0,
            tokens = policy.rate_limit and policy.rate_limit.burst or nil,
            last_refill_ms = nil
        }
    end
    setmetatable(wrapper, Resilience)
    -- Optional contract methods are only advertised when every provider in
    -- the chain can honor them, so service validation and capability checks
    -- see the same surface the wrapper can actually execute.
    if capability == "chat" and all_entries(entries, function(provider)
        return type(provider.chat_stream) == "function"
    end) then
        wrapper.chat_stream = function(self, messages, options)
            return self:_chat_stream(messages, options)
        end
    end
    if capability == "embedding" then
        if all_entries(entries, function(provider)
            return type(provider.embed) == "function"
        end) then
            wrapper.embed = function(self, input, options)
                return self:_embed(input, options)
            end
        end
        if all_entries(entries, function(provider)
            return type(provider.embed) == "function"
                or type(provider.embed_many) == "function"
        end) then
            wrapper.embed_many = function(self, inputs, options)
                return self:_embed_many(inputs, options)
            end
        end
        if all_entries(entries, function(provider)
            return type(provider.embed_async) == "function"
        end) then
            wrapper.embed_async = function(self, input, options)
                return self:_embed_async(input, options)
            end
        end
        if all_entries(entries, function(provider)
            return type(provider.embed_async) == "function"
                or type(provider.embed_many_async) == "function"
        end) then
            wrapper.embed_many_async = function(self, inputs, options)
                return self:_embed_many_async(inputs, options)
            end
        end
    end
    local saw_readiness = false
    for _, entry in ipairs(entries) do
        if type(entry.provider.ready_async) == "function" then
            saw_readiness = true
            break
        end
    end
    if saw_readiness then
        wrapper.ready_async = function(self, options)
            return self:_ready_async(options)
        end
    end
    return wrapper
end

function Resilience:_now_ms()
    return self.clock()
end

function Resilience:_refill(entry, now_ms)
    local limit = entry.rate_limit
    if not limit then
        return
    end
    if entry.last_refill_ms == nil then
        entry.last_refill_ms = now_ms
        return
    end
    local elapsed_ms = math.max(0, now_ms - entry.last_refill_ms)
    entry.tokens = math.min(
        limit.burst,
        entry.tokens + elapsed_ms * limit.requests_per_second / 1000
    )
    entry.last_refill_ms = now_ms
end

function Resilience:_acquire(entry)
    local now_ms = self:_now_ms()
    local breaker = entry.circuit_breaker
    local probe = false
    if breaker then
        if entry.circuit_state == "open"
            and now_ms - entry.opened_at_ms
                >= breaker.reset_timeout * 1000 then
            entry.circuit_state = "half_open"
            entry.half_open_in_flight = 0
        end
        if entry.circuit_state == "open" then
            local remaining_ms = breaker.reset_timeout * 1000
                - (now_ms - entry.opened_at_ms)
            return nil, Errors.new("circuit_open", {
                provider = entry.name,
                message = "Circuit breaker is open for provider '"
                    .. entry.name .. "'",
                retryable = true,
                retry_after = math.max(0, remaining_ms / 1000)
            })
        end
        if entry.circuit_state == "half_open" then
            if entry.half_open_in_flight >= breaker.half_open_max_calls then
                return nil, Errors.new("circuit_open", {
                    provider = entry.name,
                    message = "Circuit breaker is half-open for provider '"
                        .. entry.name .. "' and its probe limit is reached",
                    retryable = true,
                    retry_after = 1
                })
            end
            probe = true
        end
    end

    self:_refill(entry, now_ms)
    if entry.rate_limit and entry.tokens < 1 then
        return nil, Errors.new("rate_limited", {
            provider = entry.name,
            message = "Rate limit exceeded for provider '"
                .. entry.name .. "'",
            retryable = true,
            retry_after = (1 - entry.tokens)
                / entry.rate_limit.requests_per_second
        })
    end
    if entry.rate_limit then
        entry.tokens = entry.tokens - 1
    end
    if probe then
        entry.half_open_in_flight = entry.half_open_in_flight + 1
    end
    return probe
end

function Resilience:_release_probe(entry, probe)
    if probe and entry.half_open_in_flight > 0 then
        entry.half_open_in_flight = entry.half_open_in_flight - 1
    end
end

function Resilience:_record_success(entry, probe)
    self:_release_probe(entry, probe)
    entry.consecutive_failures = 0
    entry.circuit_state = "closed"
    entry.opened_at_ms = nil
    entry.half_open_in_flight = 0
end

function Resilience:_record_failure(entry, probe, failure)
    self:_release_probe(entry, probe)
    if not entry.circuit_breaker or not is_retryable(failure) then
        return
    end
    entry.consecutive_failures = entry.consecutive_failures + 1
    if entry.circuit_state == "half_open"
        or entry.consecutive_failures
            >= entry.circuit_breaker.failure_threshold then
        entry.circuit_state = "open"
        entry.opened_at_ms = self:_now_ms()
        entry.half_open_in_flight = 0
    end
end

local function effective_retry(entry, options)
    local configured = entry.retry or {}
    local retry = {
        max_attempts = configured.max_attempts or 1,
        base_delay = configured.base_delay or 1,
        max_delay = configured.max_delay or 30,
        jitter = configured.jitter or 0
    }
    if options.retry_max_attempts ~= nil then
        retry.max_attempts = positive_integer(
            options.retry_max_attempts,
            "retry_max_attempts",
            MAX_RETRY_ATTEMPTS
        )
    end
    if options.retry_base_delay ~= nil then
        retry.base_delay = positive_number(
            options.retry_base_delay,
            "retry_base_delay"
        )
    end
    if options.retry_max_delay ~= nil then
        retry.max_delay = positive_number(
            options.retry_max_delay,
            "retry_max_delay"
        )
    end
    if options.retry_jitter ~= nil then
        if not Validation.is_finite_number(options.retry_jitter)
            or options.retry_jitter < 0
            or options.retry_jitter > 1 then
            fail("retry_jitter must be a number from 0 to 1")
        end
        retry.jitter = options.retry_jitter
    end
    if retry.max_delay < retry.base_delay then
        fail("retry_max_delay must be no less than retry_base_delay")
    end
    return retry
end

function Resilience:_retry_delay_ms(retry, attempt, failure)
    local delay_ms
    if Errors.is(failure)
        and type(failure.retry_after) == "number"
        and failure.retry_after > 0 then
        delay_ms = failure.retry_after * 1000
    else
        delay_ms = retry.base_delay * 1000 * (2 ^ (attempt - 1))
        if retry.jitter > 0 then
            local sample = self.random()
            if not Validation.is_finite_number(sample)
                or sample < 0
                or sample > 1 then
                fail("Resilience random source must return a number from 0 to 1")
            end
            delay_ms = delay_ms
                * (1 - retry.jitter + 2 * retry.jitter * sample)
        end
    end
    return math.floor(math.min(delay_ms, retry.max_delay * 1000))
end

--- Execute one logical operation across the fallback chain.
--- `invoke(entry, options, context)` performs one provider attempt. The
--- context carries the failure history so streaming can enrich a later
--- mid-stream error with the attempts that preceded it.
function Resilience:_execute(options, invoke)
    if options ~= nil and type(options) ~= "table" then
        fail("Provider request options must be a table")
    end
    options = options or {}
    if options._aither_is_cancelled == nil
        and Cancellation.predicate(options) ~= nil then
        -- Worker/service calls carry the predicate on the transport;
        -- surface it as the reserved option so attempts and backoff
        -- observe the same cancellation.
        options = Cancellation.with_predicate(copy_options(options))
    end
    local total_timeout = options.total_timeout or options.timeout
    if total_timeout ~= nil then
        positive_number(total_timeout, "total_timeout")
    end
    if options.timeout ~= nil then
        positive_number(options.timeout, "timeout")
    end
    local started_at_ms = self:_now_ms()
    local deadline_ms = total_timeout
        and started_at_ms + total_timeout * 1000
        or nil
    local history = {}
    local attempt_count = 0
    local last_entry = nil
    local last_failure = nil

    for _, entry in ipairs(self.entries) do
        local retry = effective_retry(entry, options)
        local entry_started_at_ms = self:_now_ms()
        local entry_deadline_ms = entry.timeout
            and entry_started_at_ms + entry.timeout * 1000
            or nil
        local entry_attempts = 0
        local entry_failure = nil
        local rejected = false

        while entry_attempts < retry.max_attempts do
            -- Cancellation is not retryable and never falls back: a
            -- caller that cancelled during an attempt or its backoff
            -- must not start another attempt on any provider.
            if Cancellation.is_cancelled(options) then
                error(
                    enrich_error(
                        Cancellation.error(entry.name),
                        entry,
                        history,
                        attempt_count
                    ),
                    0
                )
            end
            local now_ms = self:_now_ms()
            if deadline_ms and now_ms >= deadline_ms then
                if entry_attempts == 0 and last_failure == nil then
                    entry_failure = Errors.new("timeout", {
                        provider = entry.name,
                        message = "total_timeout exceeded before provider '"
                            .. entry.name .. "' could be attempted",
                        retryable = true
                    })
                    rejected = true
                end
                break
            end
            if entry_deadline_ms and now_ms >= entry_deadline_ms then
                break
            end

            local probe, rejection = self:_acquire(entry)
            if probe == nil then
                entry_failure = rejection
                rejected = entry_attempts == 0
                break
            end

            local attempt_options = copy_options(options)
            attempt_options.retry_max_attempts = 1
            attempt_options.retry_base_delay = nil
            attempt_options.retry_max_delay = nil
            attempt_options.retry_jitter = nil
            attempt_options.on_retry = nil
            local remaining_ms = deadline_ms
                and math.max(0, deadline_ms - now_ms)
                or nil
            local entry_remaining_ms = entry_deadline_ms
                and math.max(0, entry_deadline_ms - now_ms)
                or nil
            local budget_ms = remaining_ms
            if entry_remaining_ms
                and (budget_ms == nil or entry_remaining_ms < budget_ms) then
                budget_ms = entry_remaining_ms
            end
            if budget_ms ~= nil then
                attempt_options.total_timeout = budget_ms / 1000
                local call_timeout = options.timeout or budget_ms / 1000
                attempt_options.timeout = math.min(
                    call_timeout,
                    budget_ms / 1000
                )
            elseif entry.timeout ~= nil then
                attempt_options.total_timeout = entry.timeout
                attempt_options.timeout = math.min(
                    options.timeout or entry.timeout,
                    entry.timeout
                )
            end

            entry_attempts = entry_attempts + 1
            attempt_count = attempt_count + 1
            local context = {
                history = history,
                attempt_count = attempt_count,
                entry_attempts = entry_attempts,
                probe = probe,
                options = options,
                deadline_ms = deadline_ms
            }
            local ok, result = pcall(invoke, entry, attempt_options, context)
            if ok then
                -- A provider that ignores its options cannot be
                -- interrupted mid-attempt; a result produced after
                -- cancellation or the total deadline is discarded
                -- with an explicit error, never returned as success
                -- and never retried or fallen back.
                local boundary_failure = nil
                if Cancellation.is_cancelled(options) then
                    boundary_failure = Cancellation.error(entry.name)
                elseif deadline_ms ~= nil
                    and self:_now_ms() >= deadline_ms then
                    boundary_failure =
                        Cancellation.timeout_error(entry.name)
                end
                if boundary_failure ~= nil then
                    if context.defer_success
                        and type(result) == "table"
                        and type(result.close) == "function" then
                        pcall(function()
                            result:close()
                        end)
                    end
                    self:_record_failure(entry, probe, boundary_failure)
                    history[#history + 1] = error_record(
                        entry, entry_attempts, "error", boundary_failure)
                    error(
                        enrich_error(
                            boundary_failure, entry, history, attempt_count),
                        0
                    )
                end
                if not context.defer_success then
                    self:_record_success(entry, probe)
                end
                return result
            end

            entry_failure = result
            self:_record_failure(entry, probe, result)
            if not is_retryable(result) then
                history[#history + 1] = error_record(
                    entry,
                    entry_attempts,
                    "error",
                    result
                )
                error(
                    enrich_error(result, entry, history, attempt_count),
                    0
                )
            end
            if entry_attempts >= retry.max_attempts then
                break
            end

            local delay_ms = self:_retry_delay_ms(
                retry,
                entry_attempts,
                result
            )
            local after_failure_ms = self:_now_ms()
            local limit_ms = deadline_ms
            if entry_deadline_ms
                and (limit_ms == nil or entry_deadline_ms < limit_ms) then
                limit_ms = entry_deadline_ms
            end
            if limit_ms and after_failure_ms + delay_ms > limit_ms then
                break
            end
            if delay_ms > 0 then
                local sleep_ok, sleep_error = pcall(function()
                    Cancellation.sleep(
                        options,
                        entry.name,
                        delay_ms,
                        function(slice_ms)
                            self.sleep(slice_ms)
                        end
                    )
                end)
                if not sleep_ok then
                    if Errors.is(sleep_error, "cancelled") then
                        error(
                            enrich_error(
                                sleep_error,
                                entry,
                                history,
                                attempt_count
                            ),
                            0
                        )
                    end
                    error(sleep_error, 0)
                end
            end
            if type(options.on_retry) == "function" then
                pcall(options.on_retry, entry_attempts, delay_ms, result)
            end
        end

        if entry_failure ~= nil then
            history[#history + 1] = error_record(
                entry,
                entry_attempts,
                rejected and "rejected" or "error",
                entry_failure
            )
            last_entry = entry
            last_failure = entry_failure
        end
        if deadline_ms and self:_now_ms() >= deadline_ms then
            break
        end
    end

    if last_failure == nil then
        last_entry = self.entries[#self.entries]
        last_failure = Errors.new("provider", {
            provider = last_entry.name,
            message = "No provider could be attempted",
            retryable = false
        })
        history[#history + 1] = error_record(
            last_entry,
            0,
            "rejected",
            last_failure
        )
    end
    error(
        enrich_error(last_failure, last_entry, history, attempt_count),
        0
    )
end

---@param messages table[]
---@param options table?
---@return table
function Resilience:chat(messages, options)
    return self:_execute(options, function(entry, attempt_options)
        return entry.provider:chat(messages, attempt_options)
    end)
end

local function wrap_stream(
    wrapper, entry, source, first_event, context, probe, options, deadline_ms
)
    local buffered = first_event
    local closed = false
    local settled = false
    local terminal = first_event.type == "completed"

    local function settle_success()
        if not settled then
            settled = true
            wrapper:_record_success(entry, probe)
        end
    end

    local function settle_failure(failure)
        if not settled then
            settled = true
            wrapper:_record_failure(entry, probe, failure)
        end
    end

    local function settle_abandoned()
        if not settled then
            settled = true
            wrapper:_release_probe(entry, probe)
        end
    end
    local history = {}
    for index, record in ipairs(context.history) do
        history[index] = record
    end
    local attempt_count = context.attempt_count
    local entry_attempts = context.entry_attempts

    local function enrich_stream_error(failure)
        local records = {}
        for index, record in ipairs(history) do
            records[index] = record
        end
        records[#records + 1] = error_record(
            entry,
            entry_attempts,
            "error",
            failure
        )
        return enrich_error(failure, entry, records, attempt_count)
    end

    local function boundary_failure()
        if Cancellation.is_cancelled(options) then
            return Cancellation.error(entry.name)
        end
        if deadline_ms ~= nil and wrapper:_now_ms() >= deadline_ms then
            return Cancellation.timeout_error(entry.name)
        end
        return nil
    end

    return {
        next = function()
            if closed then
                return nil
            end
            local failure = boundary_failure()
            if failure ~= nil then
                closed = true
                buffered = nil
                pcall(function()
                    source:close()
                end)
                settle_failure(failure)
                error(enrich_stream_error(failure), 0)
            end
            if buffered ~= nil then
                local event = buffered
                buffered = nil
                if terminal then
                    closed = true
                    settle_success()
                    local ok, close_error = pcall(function()
                        source:close()
                    end)
                    if not ok then
                        error(close_error, 0)
                    end
                end
                return event
            end
            if terminal then
                closed = true
                return nil
            end
            local ok, event = pcall(function()
                return source:next()
            end)
            if not ok then
                closed = true
                pcall(function()
                    source:close()
                end)
                settle_failure(event)
                error(enrich_stream_error(event), 0)
            end
            local failure = boundary_failure()
            if failure ~= nil then
                closed = true
                pcall(function()
                    source:close()
                end)
                settle_failure(failure)
                error(enrich_stream_error(failure), 0)
            end
            if event == nil then
                closed = true
                local failure = Errors.new("provider", {
                    provider = entry.name,
                    message = "Chat provider stream ended before completion",
                    retryable = false
                })
                settle_failure(failure)
                error(enrich_stream_error(failure), 0)
            end
            if type(event) ~= "table" or type(event.type) ~= "string" then
                closed = true
                pcall(function()
                    source:close()
                end)
                local failure = Errors.new("provider", {
                    provider = entry.name,
                    message = "Chat provider returned an invalid stream event",
                    retryable = false
                })
                settle_failure(failure)
                error(enrich_stream_error(failure), 0)
            end
            if event.type == "completed" then
                terminal = true
                closed = true
                settle_success()
                local close_ok, close_error = pcall(function()
                    source:close()
                end)
                if not close_ok then
                    error(close_error, 0)
                end
            end
            return event
        end,
        close = function()
            if closed then
                return
            end
            closed = true
            settle_abandoned()
            source:close()
        end
    }
end

---@param messages table[]
---@param options table?
---@return table
function Resilience:_chat_stream(messages, options)
    if not all_entries(self.entries, function(provider)
        return type(provider.chat_stream) == "function"
    end) then
        error("Configured chat provider does not support streaming", 2)
    end
    return self:_execute(options, function(entry, attempt_options, context)
        local source = entry.provider:chat_stream(messages, attempt_options)
        if type(source) ~= "table"
            or type(source.next) ~= "function"
            or type(source.close) ~= "function" then
            error(
                "Chat provider must return a stream with next and close methods",
                0
            )
        end
        local ok, first_event = pcall(function()
            return source:next()
        end)
        if not ok then
            pcall(function()
                source:close()
            end)
            error(first_event, 0)
        end
        if first_event == nil then
            pcall(function()
                source:close()
            end)
            error(Errors.new("provider", {
                provider = entry.name,
                message = "Chat provider stream ended before completion",
                retryable = false
            }), 0)
        end
        if type(first_event) ~= "table"
            or type(first_event.type) ~= "string" then
            pcall(function()
                source:close()
            end)
            error(Errors.new("provider", {
                provider = entry.name,
                message = "Chat provider returned an invalid stream event",
                retryable = false
            }), 0)
        end
        context.defer_success = true
        return wrap_stream(
            self,
            entry,
            source,
            first_event,
            context,
            context.probe,
            context.options,
            context.deadline_ms
        )
    end)
end

local function embed_with(entry, input, options, asynchronous)
    local provider = entry.provider
    if asynchronous then
        if type(provider.embed_async) ~= "function" then
            error(
                "Embedding provider does not support asynchronous service operations",
                0
            )
        end
        return provider:embed_async(input, options)
    end
    if type(provider.embed) ~= "function" then
        error("Embedding provider does not support synchronous embeddings", 0)
    end
    return provider:embed(input, options)
end

local function embed_many_with(entry, inputs, options, asynchronous)
    local provider = entry.provider
    local batch = asynchronous and provider.embed_many_async
        or provider.embed_many
    if type(batch) == "function" then
        return batch(provider, inputs, options)
    end
    local results = {}
    for index, input in ipairs(inputs) do
        results[index] = embed_with(entry, input, options, asynchronous)
    end
    return results
end

---@param input string
---@param options table?
---@return table
function Resilience:_embed(input, options)
    return self:_execute(options, function(entry, attempt_options)
        return embed_with(entry, input, attempt_options, false)
    end)
end

---@param inputs string[]
---@param options table?
---@return table[]
function Resilience:_embed_many(inputs, options)
    return self:_execute(options, function(entry, attempt_options)
        return embed_many_with(entry, inputs, attempt_options, false)
    end)
end

---@param input string
---@param options table
---@return table
function Resilience:_embed_async(input, options)
    return self:_execute(options, function(entry, attempt_options)
        return embed_with(entry, input, attempt_options, true)
    end)
end

---@param inputs string[]
---@param options table
---@return table[]
function Resilience:_embed_many_async(inputs, options)
    return self:_execute(options, function(entry, attempt_options)
        return embed_many_with(entry, inputs, attempt_options, true)
    end)
end

--- Ready when any provider in the chain reports ready. Readiness does not
--- consume rate-limit tokens or circuit-breaker probes.
---@param options table?
---@return boolean
function Resilience:_ready_async(options)
    options = options or {}
    local saw_readiness = false
    for _, entry in ipairs(self.entries) do
        if type(entry.provider.ready_async) == "function" then
            saw_readiness = true
            local ready_options = Cancellation.with_predicate(
                copy_options(options))
            if entry.timeout ~= nil then
                ready_options.timeout = math.min(
                    ready_options.timeout or entry.timeout,
                    entry.timeout
                )
                ready_options.total_timeout = math.min(
                    ready_options.total_timeout or entry.timeout,
                    entry.timeout
                )
            end
            local ok, ready = pcall(
                entry.provider.ready_async,
                entry.provider,
                ready_options
            )
            if ok and ready == true then
                return true
            end
        end
    end
    return not saw_readiness
end

--- Snapshot of breaker and rate-limit state for diagnostics and tests.
---@return table[]
function Resilience:resilience_status()
    local now_ms = self:_now_ms()
    local status = {}
    for index, entry in ipairs(self.entries) do
        self:_refill(entry, now_ms)
        status[index] = {
            provider = entry.name,
            model = entry.provider.model,
            circuit_state = entry.circuit_breaker
                and entry.circuit_state
                or nil,
            consecutive_failures = entry.consecutive_failures,
            tokens = entry.tokens
        }
    end
    return status
end

--- Close every provider in the chain that exposes close.
---@return boolean? ok
---@return string? error
function Resilience:close()
    if self.closed then
        return true
    end
    self.closed = true
    local errors = {}
    local closed = {}
    for _, entry in ipairs(self.entries) do
        local provider = entry.provider
        if type(provider.close) == "function" and not closed[provider] then
            closed[provider] = true
            local ok, result, close_error = pcall(provider.close, provider)
            if not ok then
                errors[#errors + 1] = tostring(result)
            elseif result == false
                or (result == nil and close_error ~= nil) then
                errors[#errors + 1] = tostring(
                    close_error or "provider close returned false"
                )
            end
        end
    end
    if #errors > 0 then
        return false, table.concat(errors, "; ")
    end
    return true
end

return Resilience
