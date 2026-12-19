local Errors = require("aither.errors")
local Fixture = require("aither.providers.fake.fixture")
local Validation = require("aither.utils.validation")

--- Record real provider conversations to a replayable fixture.
---
--- The recorder wraps any chat provider and behaves as that provider, so it
--- can sit in the Runtime configuration in place of the real one:
---
---     local Recorder = require("aither.testing.recorder")
---     local recorder = Recorder.new(real_provider, {
---         path = "tests/fixtures/recorded/support-chat.json"
---     })
---     local runtime = Aither.new({ chat_provider = recorder, ... })
---
--- Every completed chat or chat-stream exchange is appended to the fixture
--- and, when `path` is set, written to disk immediately. Requests and
--- responses are redacted before storage: credential-shaped keys
--- (`api_key`, `authorization`, `token`, ...), bearer tokens, `sk-...`
--- style keys, and any literal strings listed in `redact_strings` never
--- reach the file. Inline media data, reasoning text and deltas, and
--- provider state are likewise replaced with `[redacted]`. Message text
--- content is otherwise stored verbatim — review a
--- fixture before committing it, exactly like any other test data.
---
--- SDK hosts record through provider configuration instead:
--- `chat = { provider = "ollama", model = "...", record = { path = "..." } }`
--- wraps the configured provider the same way.
---
--- Replay the fixture with the fake provider (`replay_path`), which returns
--- the recorded responses byte-identically with zero network access.
local Recorder = {}
Recorder.__index = Recorder

local function recorded_error(failure, literal_secrets)
    local record
    if Errors.is(failure) then
        record = {
            kind = failure.kind or "provider",
            message = tostring(failure.message or failure.kind or "provider error")
        }
        for _, name in ipairs({ "provider", "status", "retryable", "retry_after" }) do
            if failure[name] ~= nil then
                record[name] = failure[name]
            end
        end
    else
        record = {
            kind = "provider",
            message = tostring(failure)
        }
    end
    return Fixture.redact(record, literal_secrets)
end

---@class RecorderOptions
---@field path string? Fixture file written after every exchange.
---@field redact_strings string[]? Literal secrets to scrub anywhere.
---@field provider_name string? Informational provider label for the fixture.

---@param provider table Chat provider to wrap.
---@param options RecorderOptions?
---@return table recorder Provider-compatible recorder.
function Recorder.new(provider, options)
    if type(provider) ~= "table" or type(provider.chat) ~= "function" then
        error("Recorder requires a chat provider with a chat function", 2)
    end
    options = options or {}
    if type(options) ~= "table" then
        error("Recorder options must be a table", 2)
    end
    for key in pairs(options) do
        if key ~= "path" and key ~= "redact_strings"
            and key ~= "provider_name" then
            error("Recorder does not support option '" .. tostring(key) .. "'", 2)
        end
    end
    if options.path ~= nil
        and not Validation.is_non_empty_string(options.path) then
        error("Recorder path must be a non-empty string", 2)
    end
    if options.redact_strings ~= nil then
        if type(options.redact_strings) ~= "table" then
            error("Recorder redact_strings must be an array of strings", 2)
        end
        for index, secret in ipairs(options.redact_strings) do
            if type(secret) ~= "string" then
                error(
                    "Recorder redact_strings[" .. index .. "] must be a string",
                    2
                )
            end
        end
    end

    local recorder = {
        wrapped = provider,
        model = provider.model,
        path = options.path,
        redact_strings = options.redact_strings,
        exchanges = {},
        fixture_provider = options.provider_name,
        fixture_model = provider.model
    }
    -- Capability flags and other provider fields delegate to the wrapped
    -- provider so the Runtime sees the same contract.
    return setmetatable(recorder, {
        __index = function(_, key)
            local value = Recorder[key]
            if value ~= nil then
                return value
            end
            return provider[key]
        end
    })
end

function Recorder:_request(messages, options)
    local request = {
        messages = Fixture.redact(messages, self.redact_strings)
    }
    if options ~= nil then
        local recorded_options = Fixture.redact(options, self.redact_strings)
        if type(recorded_options) == "table"
            and next(recorded_options) ~= nil then
            request.options = recorded_options
        end
    end
    return request
end

function Recorder:_append(exchange)
    self.exchanges[#self.exchanges + 1] = exchange
    if self.path then
        Fixture.save(self.path, self:fixture())
    end
end

---@param messages table[]
---@param options table?
---@return table
function Recorder:chat(messages, options)
    local request = self:_request(messages, options)
    local ok, response = pcall(function()
        return self.wrapped:chat(messages, options)
    end)
    if not ok then
        self:_append({
            request = request,
            error = recorded_error(response, self.redact_strings)
        })
        error(response, 0)
    end
    self:_append({
        request = request,
        response = Fixture.redact(response, self.redact_strings)
    })
    return response
end

---@param messages table[]
---@param options table?
---@return table
function Recorder:chat_stream(messages, options)
    if type(self.wrapped.chat_stream) ~= "function" then
        error("Configured chat provider does not support streaming", 2)
    end
    local request = self:_request(messages, options)
    local ok, stream = pcall(function()
        return self.wrapped:chat_stream(messages, options)
    end)
    if not ok then
        self:_append({
            request = request,
            error = recorded_error(stream, self.redact_strings)
        })
        error(stream, 0)
    end

    local recorder = self
    local deltas = {}
    local reasoning_deltas = {}
    local recorded = false
    local function record(outcome)
        if recorded then
            return
        end
        recorded = true
        local stream_record = { deltas = deltas }
        if #reasoning_deltas > 0 then
            stream_record.reasoning_deltas = reasoning_deltas
        end
        for key, value in pairs(outcome) do
            stream_record[key] = value
        end
        recorder:_append({
            request = request,
            stream = stream_record
        })
    end

    return {
        next = function()
            local event_ok, event = pcall(function()
                return stream:next()
            end)
            if not event_ok then
                record({
                    error = recorded_error(event, recorder.redact_strings)
                })
                error(event, 0)
            end
            if event == nil then
                -- A stream closed before completion records nothing: the
                -- exchange never produced a replayable outcome.
                return nil
            end
            if event.type == "delta" then
                deltas[#deltas + 1] = event.content
            elseif event.type == "reasoning_delta" then
                -- Reasoning is sensitive: the fixture keeps only the
                -- event count, never the text.
                reasoning_deltas[#reasoning_deltas + 1] = Fixture.REDACTED
            elseif event.type == "completed" then
                record({
                    response = Fixture.redact(
                        event.response,
                        recorder.redact_strings
                    )
                })
            end
            return event
        end,
        close = function()
            stream:close()
        end
    }
end

--- The recorded conversation as a fixture table (deep copy).
---@return table
function Recorder:fixture()
    local fixture = {
        version = Fixture.VERSION,
        kind = Fixture.KIND,
        exchanges = Fixture.deep_copy(self.exchanges)
    }
    if self.fixture_provider ~= nil then
        fixture.provider = self.fixture_provider
    end
    if self.fixture_model ~= nil then
        fixture.model = self.fixture_model
    end
    return fixture
end

--- Write the current fixture to a JSON file.
---@param path string
function Recorder:save(path)
    Fixture.save(path, self:fixture())
end

--- Number of exchanges recorded so far.
---@return integer
function Recorder:exchange_count()
    return #self.exchanges
end

return Recorder
