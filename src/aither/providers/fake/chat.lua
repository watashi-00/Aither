local Cancellation = require("aither.transport.cancellation")
local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")
local Errors = require("aither.errors")
local Fixture = require("aither.providers.fake.fixture")
local ProviderHTTP = require("aither.providers.commons.provider_http")
local Validation = require("aither.utils.validation")

--- Deterministic, scriptable fake chat provider for tests.
---
--- The provider never touches the network. Each chat or chat-stream call
--- consumes the next scripted step (or the next recorded exchange in replay
--- mode), so agent-loop, tool, streaming, structured-output, and retry
--- scenarios run identically on every run and in every SDK: the whole
--- configuration is JSON-compatible and travels through the normal provider
--- configuration path (`provider = "fake"`).
---
--- Script steps:
---
---     { content = "hello" }
---     { content = "", tool_calls = {
---         { name = "get_time", arguments = { zone = "UTC" } } } }
---     { deltas = { "Hel", "lo" }, content = "Hello" }
---     { reasoning = "thinking", content = "answer" }
---     { reasoning_deltas = { "thi", "nking" }, content = "answer" }
---     { error = { message = "rate limited", status = 429,
---                 retryable = true, retry_after = 1 } }
---     { content = "slow", latency_ms = 250 }
---
--- A step may also set `finish_reason`, `usage`, `delta_size` (split
--- `content` into fixed-size streaming deltas), and the match assertions
--- `match_contains` / `match_not_contains` (the last message contains /
--- does not contain a substring), `match_history_contains` (some
--- message in the conversation contains a substring), and
--- `match_history_not_contains` (no message contains it), and
--- `match_top_level_options` (the provider call carries these options at
--- the top level, not inside the generation `options` sub-table), so
--- script drift fails loudly instead of silently answering the wrong turn.
---
--- Retry options (`retry_max_attempts`, `retry_base_delay`,
--- `retry_max_delay`) behave exactly as in the bundled HTTP providers: a
--- retryable scripted error consumes one step per attempt and the shared
--- retry policy drives backoff and the `on_retry` callback. Streaming
--- retries only before the first delta, matching the documented contract.
---
--- Replay mode (`replay` fixture table or `replay_path` JSON file) answers
--- from a recorded conversation instead of a script; see
--- `aither.providers.fake.fixture` for the format. By default each request
--- is verified against the recorded messages so a changed prompt fails
--- instead of replaying a stale answer (`verify_requests = false` opts out).
local FakeChat = {}
FakeChat.__index = FakeChat

local PROVIDER_NAME = "Fake chat provider"

local OPTION_NAMES = {
    model = true,
    script = true,
    replay = true,
    replay_path = true,
    verify_requests = true,
    on_exhausted = true,
    latency_ms = true,
    sleep_ms = true,
    monotonic_ms = true
}

local STEP_NAMES = {
    content = true,
    reasoning = true,
    reasoning_deltas = true,
    provider_state = true,
    match_history_provider_state = true,
    tool_calls = true,
    finish_reason = true,
    usage = true,
    deltas = true,
    delta_size = true,
    latency_ms = true,
    match_contains = true,
    match_not_contains = true,
    match_history_contains = true,
    match_history_not_contains = true,
    match_top_level_options = true,
    error = true
}

local function step_error(index, message)
    error(PROVIDER_NAME .. " script step " .. index .. ": " .. message, 3)
end

local function validate_tool_calls(step, index)
    if step.tool_calls == nil then
        return
    end
    if type(step.tool_calls) ~= "table" then
        step_error(index, "tool_calls must be an array")
    end
    local is_dense, count = Validation.is_dense_array(step.tool_calls)
    if not is_dense or count == 0 then
        step_error(index, "tool_calls must be a non-empty dense array")
    end
    for call_index, call in ipairs(step.tool_calls) do
        if type(call) ~= "table"
            or not Validation.is_non_empty_string(call.name) then
            step_error(
                index,
                "tool_calls[" .. call_index .. "].name must be a non-empty string"
            )
        end
        if call.id ~= nil and type(call.id) ~= "string" then
            step_error(index, "tool_calls[" .. call_index .. "].id must be a string")
        end
        if call.arguments ~= nil and type(call.arguments) ~= "table" then
            step_error(
                index,
                "tool_calls[" .. call_index .. "].arguments must be a table"
            )
        end
    end
end

local function validate_step(step, index)
    if type(step) ~= "table" then
        step_error(index, "step must be a table")
    end
    for key in pairs(step) do
        if not STEP_NAMES[key] then
            step_error(index, "unsupported option '" .. tostring(key) .. "'")
        end
    end
    if step.content ~= nil and type(step.content) ~= "string" then
        step_error(index, "content must be a string")
    end
    if step.reasoning ~= nil and type(step.reasoning) ~= "string" then
        step_error(index, "reasoning must be a string")
    end
    if step.reasoning_deltas ~= nil then
        if type(step.reasoning_deltas) ~= "table" then
            step_error(index, "reasoning_deltas must be an array of strings")
        end
        local is_dense, count =
            Validation.is_dense_array(step.reasoning_deltas)
        if not is_dense then
            step_error(
                index, "reasoning_deltas must be a dense array of strings")
        end
        for delta_index = 1, count do
            local delta = step.reasoning_deltas[delta_index]
            if type(delta) ~= "string" or delta == "" then
                step_error(
                    index,
                    "reasoning_deltas[" .. delta_index
                        .. "] must be a non-empty string")
            end
        end
    end
    if step.provider_state ~= nil
        and type(step.provider_state) ~= "table" then
        step_error(index, "provider_state must be a table")
    end
    if step.match_history_provider_state ~= nil
        and type(step.match_history_provider_state) ~= "string" then
        step_error(index, "match_history_provider_state must be a string")
    end
    if step.finish_reason ~= nil
        and not Validation.is_non_empty_string(step.finish_reason) then
        step_error(index, "finish_reason must be a non-empty string")
    end
    if step.usage ~= nil and type(step.usage) ~= "table" then
        step_error(index, "usage must be a table")
    end
    if step.deltas ~= nil then
        if type(step.deltas) ~= "table" then
            step_error(index, "deltas must be an array of strings")
        end
        local is_dense, count = Validation.is_dense_array(step.deltas)
        if not is_dense then
            step_error(index, "deltas must be a dense array of strings")
        end
        for delta_index = 1, count do
            local delta = step.deltas[delta_index]
            if type(delta) ~= "string" or delta == "" then
                step_error(
                    index,
                    "deltas[" .. delta_index .. "] must be a non-empty string"
                )
            end
        end
    end
    if step.delta_size ~= nil
        and not Validation.is_positive_integer(step.delta_size) then
        step_error(index, "delta_size must be a positive integer")
    end
    if step.latency_ms ~= nil
        and not Validation.is_non_negative_integer(step.latency_ms) then
        step_error(index, "latency_ms must be a non-negative integer")
    end
    if step.match_contains ~= nil and type(step.match_contains) ~= "string" then
        step_error(index, "match_contains must be a string")
    end
    if step.match_not_contains ~= nil
        and type(step.match_not_contains) ~= "string" then
        step_error(index, "match_not_contains must be a string")
    end
    if step.match_history_contains ~= nil
        and type(step.match_history_contains) ~= "string" then
        step_error(index, "match_history_contains must be a string")
    end
    if step.match_history_not_contains ~= nil
        and type(step.match_history_not_contains) ~= "string" then
        step_error(index, "match_history_not_contains must be a string")
    end
    if step.match_top_level_options ~= nil
        and type(step.match_top_level_options) ~= "table" then
        step_error(index, "match_top_level_options must be a table")
    end
    if step.error ~= nil then
        if type(step.error) == "string" then
            if step.error == "" then
                step_error(index, "error message must not be empty")
            end
        elseif type(step.error) == "table" then
            if not Validation.is_non_empty_string(step.error.message) then
                step_error(index, "error.message must be a non-empty string")
            end
        else
            step_error(index, "error must be a string or a table")
        end
        if step.content ~= nil or step.tool_calls ~= nil
            or step.reasoning ~= nil then
            step_error(
                index,
                "error steps cannot also carry content, reasoning, "
                    .. "or tool_calls")
        end
    end
    validate_tool_calls(step, index)
end

local function exchange_to_step(exchange)
    local step = { recorded_request = exchange.request }
    if exchange.response ~= nil then
        step.recorded_response = exchange.response
    elseif exchange.error ~= nil then
        step.error = exchange.error
    elseif exchange.stream ~= nil then
        step.deltas = exchange.stream.deltas
        step.reasoning_deltas = exchange.stream.reasoning_deltas
        if exchange.stream.response ~= nil then
            step.recorded_response = exchange.stream.response
        else
            step.error = exchange.stream.error
        end
    end
    return step
end

local function monotonic_clock(options)
    if type(options.monotonic_ms) == "function" then
        return options.monotonic_ms
    end
    local ok, native = pcall(require, "aither.transport.native")
    if ok and type(native.monotonic_ms) == "function" then
        return native.monotonic_ms
    end
    return function()
        return math.floor(os.clock() * 1000)
    end
end

---@class FakeChatProviderOptions
---@field model string?
---@field script table[]? Scripted steps, consumed in order.
---@field replay table? Recorded-conversation fixture table.
---@field replay_path string? Path to a recorded-conversation JSON fixture.
---@field verify_requests boolean? Verify replay requests (default true).
---@field on_exhausted "error"|"repeat_last"? Script exhaustion behavior.
---@field latency_ms integer? Default simulated latency per call.
---@field sleep_ms fun(milliseconds: integer)? Injected sleep (Lua hosts).
---@field monotonic_ms fun(): integer? Injected clock (Lua hosts).

---@param options FakeChatProviderOptions
---@return table
function FakeChat.new(options)
    options = options or {}
    if type(options) ~= "table" then
        error(PROVIDER_NAME .. " options must be a table", 2)
    end
    for key in pairs(options) do
        if not OPTION_NAMES[key] then
            error(
                PROVIDER_NAME .. " does not support option '"
                    .. tostring(key) .. "'",
                2
            )
        end
    end
    if options.model ~= nil
        and not Validation.is_non_empty_string(options.model) then
        error(PROVIDER_NAME .. " model must be a non-empty string", 2)
    end
    if options.latency_ms ~= nil
        and not Validation.is_non_negative_integer(options.latency_ms) then
        error(PROVIDER_NAME .. " latency_ms must be a non-negative integer", 2)
    end
    if options.sleep_ms ~= nil and type(options.sleep_ms) ~= "function" then
        error(PROVIDER_NAME .. " sleep_ms must be a function", 2)
    end
    if options.monotonic_ms ~= nil
        and type(options.monotonic_ms) ~= "function" then
        error(PROVIDER_NAME .. " monotonic_ms must be a function", 2)
    end
    local on_exhausted = options.on_exhausted or "error"
    if on_exhausted ~= "error" and on_exhausted ~= "repeat_last" then
        error(
            PROVIDER_NAME .. " on_exhausted must be 'error' or 'repeat_last'",
            2
        )
    end

    local sources = 0
    for _, name in ipairs({ "script", "replay", "replay_path" }) do
        if options[name] ~= nil then
            sources = sources + 1
        end
    end
    if sources ~= 1 then
        error(
            PROVIDER_NAME
                .. " requires exactly one of script, replay, or replay_path",
            2
        )
    end

    local steps
    local replaying = false
    if options.script ~= nil then
        if type(options.script) ~= "table" then
            error(PROVIDER_NAME .. " script must be an array of steps", 2)
        end
        local is_dense, count = Validation.is_dense_array(options.script)
        if not is_dense or count == 0 then
            error(
                PROVIDER_NAME .. " script must be a non-empty dense array",
                2
            )
        end
        steps = {}
        for index = 1, count do
            validate_step(options.script[index], index)
            steps[index] = Fixture.deep_copy(options.script[index])
        end
    else
        local fixture = options.replay
        if fixture == nil then
            fixture = Fixture.load(options.replay_path)
        else
            local valid, message = Fixture.validate(fixture)
            if not valid then
                error(PROVIDER_NAME .. " replay: " .. message, 2)
            end
        end
        if #fixture.exchanges == 0 then
            error(PROVIDER_NAME .. " replay fixture has no exchanges", 2)
        end
        replaying = true
        steps = {}
        for index, exchange in ipairs(fixture.exchanges) do
            steps[index] = exchange_to_step(Fixture.deep_copy(exchange))
        end
    end

    local clock = monotonic_clock(options)
    local provider = {
        model = options.model or "fake-model",
        supports_worker_transport = false,
        supports_tools = true,
        supports_structured_output = true,
        supported_content_types = {
            text = true,
            image = true,
            audio = true,
            reasoning = true
        },
        supported_chat_options = {
            temperature = true,
            top_p = true,
            max_output_tokens = true,
            seed = true,
            stop = true
        },
        -- Mirror the bundled providers' reasoning switches so scenarios
        -- can pin top-level placement through the tool loop.
        top_level_options = {
            think = true,
            thinking = true,
            reasoning = true,
            reasoning_effort = true,
            keep_alive = true,
            format = true
        },
        steps = steps,
        replaying = replaying,
        verify_requests = options.verify_requests ~= false,
        on_exhausted = on_exhausted,
        latency_ms = options.latency_ms or 0,
        sleep_ms = options.sleep_ms,
        next_step = 1,
        calls = {},
        transport = {
            monotonic_ms = clock,
            sleep_ms = options.sleep_ms
        }
    }
    return setmetatable(provider, FakeChat)
end

function FakeChat:_sleep(milliseconds, call_options)
    if milliseconds <= 0 then
        return
    end
    -- Simulated latency honors the caller's cancellation token, like a
    -- real provider call interrupted in flight.
    Cancellation.sleep(call_options, PROVIDER_NAME, milliseconds, function(slice_ms)
        if self.sleep_ms then
            self.sleep_ms(slice_ms)
            return
        end
        local deadline = self.transport.monotonic_ms() + slice_ms
        while self.transport.monotonic_ms() < deadline do
            -- Simulated latency without an injected sleep: busy-wait on
            -- the monotonic clock, like the shared provider retry policy.
        end
    end)
end

function FakeChat:_take_step(messages, call_options)
    local index = self.next_step
    local step = self.steps[index]
    if step == nil then
        if self.on_exhausted == "repeat_last" then
            index = #self.steps
            step = self.steps[index]
        else
            local source = self.replaying and "recorded exchanges" or "script"
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " " .. source
                        .. " exhausted after " .. #self.steps
                        .. " step(s); add steps or set on_exhausted",
                    retryable = false
                }),
                0
            )
        end
    end
    self.next_step = index + 1
    self.calls[#self.calls + 1] = {
        step = index,
        messages = Fixture.deep_copy(messages)
    }

    if step.match_contains ~= nil then
        local last = messages[#messages]
        local content = last and Content.text_of(last.content) or ""
        if not content:find(step.match_contains, 1, true) then
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " script step " .. index
                        .. " expected the last message to contain '"
                        .. step.match_contains .. "'",
                    retryable = false
                }),
                0
            )
        end
    end

    if step.match_not_contains ~= nil then
        local last = messages[#messages]
        local content = last and Content.text_of(last.content) or ""
        if content:find(step.match_not_contains, 1, true) then
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " script step " .. index
                        .. " expected the last message not to contain '"
                        .. step.match_not_contains .. "'",
                    retryable = false
                }),
                0
            )
        end
    end

    if step.match_history_contains ~= nil then
        local found = false
        for _, message in ipairs(messages) do
            if Content.text_of(message.content):find(
                    step.match_history_contains, 1, true) then
                found = true
                break
            end
        end
        if not found then
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " script step " .. index
                        .. " expected some message to contain '"
                        .. step.match_history_contains .. "'",
                    retryable = false
                }),
                0
            )
        end
    end

    if step.match_history_not_contains ~= nil then
        for _, message in ipairs(messages) do
            if Content.text_of(message.content):find(
                    step.match_history_not_contains, 1, true) then
                error(
                    Errors.new("provider", {
                        provider = "fake",
                        message = PROVIDER_NAME .. " script step " .. index
                            .. " expected no message to contain '"
                            .. step.match_history_not_contains .. "'",
                        retryable = false
                    }),
                    0
                )
            end
        end
    end

    if step.match_history_provider_state ~= nil then
        local found = false
        local function search(value)
            if found then
                return
            end
            if type(value) == "string" then
                if value:find(
                        step.match_history_provider_state, 1, true) then
                    found = true
                end
            elseif type(value) == "table" then
                for _, entry in pairs(value) do
                    search(entry)
                end
            end
        end
        for _, message in ipairs(messages) do
            for _, part in ipairs(Content.parts(message.content) or {}) do
                if part.type == "reasoning" then
                    search(part.provider_state)
                end
            end
        end
        if not found then
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " script step " .. index
                        .. " expected reasoning provider state containing '"
                        .. step.match_history_provider_state .. "'",
                    retryable = false
                }),
                0
            )
        end
    end

    if step.match_top_level_options ~= nil then
        call_options = call_options or {}
        for name, expected in pairs(step.match_top_level_options) do
            local nested = type(call_options.options) == "table"
                and call_options.options[name] or nil
            if nested ~= nil
                or not Fixture.deep_equal(call_options[name], expected) then
                error(
                    Errors.new("provider", {
                        provider = "fake",
                        message = PROVIDER_NAME .. " script step " .. index
                            .. " expected top-level option '" .. name
                            .. "' on the provider call",
                        retryable = false
                    }),
                    0
                )
            end
        end
    end

    if self.replaying and self.verify_requests and step.recorded_request then
        local recorded = step.recorded_request.messages
        if not Fixture.deep_equal(messages, recorded) then
            error(
                Errors.new("provider", {
                    provider = "fake",
                    message = PROVIDER_NAME .. " replay request " .. index
                        .. " does not match the recorded conversation; "
                        .. "re-record the fixture or set verify_requests = false",
                    retryable = false
                }),
                0
            )
        end
    end

    return step, index
end

local function step_failure(step)
    local failure = step.error
    if type(failure) == "string" then
        return Errors.new("provider", {
            provider = "fake",
            message = failure,
            retryable = false
        })
    end
    local fields = {}
    for key, value in pairs(failure) do
        if key ~= "kind" then
            fields[key] = Fixture.deep_copy(value)
        end
    end
    fields.provider = fields.provider or "fake"
    if fields.retryable == nil then
        fields.retryable = false
    end
    return Errors.new(failure.kind or "provider", fields)
end

local function synthetic_usage(messages, content)
    local prompt_bytes = 0
    for _, message in ipairs(messages) do
        prompt_bytes = prompt_bytes + #Content.text_of(message.content)
    end
    return {
        prompt_tokens = prompt_bytes,
        completion_tokens = #content,
        total_tokens = prompt_bytes + #content
    }
end

function FakeChat:_response(step, step_index, messages)
    if step.recorded_response ~= nil then
        return Fixture.deep_copy(step.recorded_response)
    end
    local content = step.content or ""
    local reasoning = step.reasoning
    if reasoning == nil and step.reasoning_deltas ~= nil then
        reasoning = table.concat(step.reasoning_deltas)
    end
    local message = { role = "assistant" }
    if reasoning ~= nil or step.provider_state ~= nil then
        message.content = Content.collapse({
            {
                type = "reasoning",
                text = reasoning,
                provider = "fake",
                provider_state = step.provider_state
                    and Fixture.deep_copy(step.provider_state) or nil
            },
            { type = "text", text = content }
        })
    else
        message.content = content
    end
    if step.tool_calls ~= nil then
        message.tool_calls = {}
        for call_index, call in ipairs(step.tool_calls) do
            message.tool_calls[call_index] = {
                id = call.id
                    or ("fake-call-" .. step_index .. "-" .. call_index),
                name = call.name,
                arguments = Fixture.deep_copy(call.arguments or {})
            }
        end
    end
    return {
        model = self.model,
        finish_reason = step.finish_reason
            or (step.tool_calls and "tool_calls" or "stop"),
        message = message,
        usage = step.usage and Fixture.deep_copy(step.usage)
            or synthetic_usage(messages, content)
    }
end

function FakeChat:_attempt(messages, call_options)
    local step, index = self:_take_step(messages, call_options)
    self:_sleep(step.latency_ms or self.latency_ms, call_options)
    if step.error ~= nil then
        error(step_failure(step), 0)
    end
    return self:_response(step, index, messages)
end

local function validate_call_options(options)
    options = options or {}
    if type(options) ~= "table" then
        error(PROVIDER_NAME .. " request options must be a table", 3)
    end
    return options
end

---@param messages table[]
---@param options table
---@return table
function FakeChat:chat(messages, options)
    options = validate_call_options(options)
    if options.stream == true then
        error(PROVIDER_NAME .. " does not accept stream=true; use chat_stream", 2)
    end
    Contract.validate_messages(messages)
    local response = ProviderHTTP.execute_with_retry(
        function()
            return self:_attempt(messages, options)
        end,
        self,
        options,
        PROVIDER_NAME,
        options.on_retry
    )
    return response
end

local function step_deltas(step, response)
    if step.deltas ~= nil then
        local deltas = {}
        for index, delta in ipairs(step.deltas) do
            deltas[index] = delta
        end
        return deltas
    end
    local content = Content.text_of(response.message.content)
    if content == "" then
        return {}
    end
    if step.delta_size ~= nil then
        local deltas = {}
        local position = 1
        while position <= #content do
            deltas[#deltas + 1] = content:sub(
                position,
                position + step.delta_size - 1
            )
            position = position + step.delta_size
        end
        return deltas
    end
    return { content }
end

---@param messages table[]
---@param options table
---@return table
function FakeChat:chat_stream(messages, options)
    options = validate_call_options(options)
    Contract.validate_messages(messages)

    -- Resolve the first outcome eagerly, like a real provider opening the
    -- HTTP stream: retryable failures before the first delta consume the
    -- next step under the shared retry policy, while a failure scripted
    -- after deltas surfaces mid-stream and is never retried.
    local resolved = ProviderHTTP.execute_with_retry(
        function()
            local step, index = self:_take_step(messages, options)
            self:_sleep(step.latency_ms or self.latency_ms, options)
            if step.error ~= nil
                and (step.deltas == nil or #step.deltas == 0)
                and (step.reasoning_deltas == nil
                    or #step.reasoning_deltas == 0) then
                error(step_failure(step), 0)
            end
            return { step = step, index = index }
        end,
        self,
        options,
        PROVIDER_NAME,
        options.on_retry
    )
    local step = resolved.step
    local response = nil
    local deltas
    if step.error ~= nil then
        deltas = step_deltas(step, { message = { content = "" } })
    else
        response = self:_response(step, resolved.index, messages)
        deltas = step_deltas(step, response)
    end

    local reasoning_deltas = step.reasoning_deltas or {}
    if step.reasoning_deltas == nil and step.reasoning ~= nil
        and step.reasoning ~= "" then
        reasoning_deltas = { step.reasoning }
    end
    local position = 0
    local closed = false
    return {
        next = function()
            if closed then
                return nil
            end
            position = position + 1
            if position <= #reasoning_deltas then
                return {
                    type = "reasoning_delta",
                    content = reasoning_deltas[position]
                }
            end
            local delta_index = position - #reasoning_deltas
            if delta_index <= #deltas then
                return { type = "delta", content = deltas[delta_index] }
            end
            closed = true
            if step.error ~= nil then
                error(step_failure(step), 0)
            end
            return { type = "completed", response = response }
        end,
        close = function()
            closed = true
        end
    }
end

---@return boolean
function FakeChat:ready_async()
    return true
end

--- Number of chat/chat-stream attempts consumed so far (Lua hosts only;
--- SDK hosts observe behavior through responses and tool events).
---@return integer
function FakeChat:call_count()
    return #self.calls
end

--- Rewind to the first script step / recorded exchange and forget calls.
function FakeChat:reset()
    self.next_step = 1
    self.calls = {}
end

return FakeChat
