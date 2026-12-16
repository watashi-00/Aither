package.path = "src/?.lua;src/?/init.lua;" .. package.path

local Errors = require("aither.errors")
local HostBootstrap = require("aither.host.bootstrap")
local Resilience = require("aither.providers.commons.resilience")

local function assert_equal(actual, expected, message)
    assert(
        actual == expected,
        (message or "values differ")
            .. ": expected " .. tostring(expected)
            .. ", got " .. tostring(actual)
    )
end

local function assert_error(fn, fragment)
    local ok, err = pcall(fn)
    assert(not ok, "expected an error containing: " .. fragment)
    assert(
        tostring(err):find(fragment, 1, true),
        "expected error containing '" .. fragment .. "', got: " .. tostring(err)
    )
    return err
end

local function user(content)
    return { { role = "user", content = content or "hi" } }
end

local function retryable(message, status)
    return Errors.new("upstream_http", {
        message = message,
        status = status or 503,
        retryable = true
    })
end

local function chat_provider(model, behavior)
    local provider = {
        model = model,
        supports_worker_transport = true,
        supports_tools = true,
        supports_structured_output = true,
        supported_chat_options = { temperature = true },
        service_option_allowlist = { temperature = true },
        calls = 0
    }
    function provider:chat(messages, options)
        self.calls = self.calls + 1
        return behavior(self, messages, options)
    end
    return provider
end

local function success(model, content)
    return {
        model = model,
        finish_reason = "stop",
        message = { role = "assistant", content = content }
    }
end

-- Retry with deterministic jitter, then ordered fallback.
do
    local clock = 0
    local sleeps = {}
    local samples = { 0, 1 }
    local primary = chat_provider("primary-model", function()
        error(retryable("primary unavailable"), 0)
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "fallback answer")
    end)
    local provider = Resilience.wrap({
        {
            name = "primary",
            provider = primary,
            resilience = Resilience.validate({
                retry = {
                    max_attempts = 3,
                    base_delay = 1,
                    max_delay = 10,
                    jitter = 0.5
                }
            }, "chat")
        },
        { name = "fallback", provider = fallback }
    }, "chat", {
        clock = function() return clock end,
        sleep = function(milliseconds)
            sleeps[#sleeps + 1] = milliseconds
            clock = clock + milliseconds
        end,
        random = function()
            return table.remove(samples, 1)
        end
    })

    local retries = {}
    local response = provider:chat(user(), {
        total_timeout = 30,
        on_retry = function(attempt, delay_ms)
            retries[#retries + 1] = { attempt, delay_ms }
        end
    })
    assert_equal(response.message.content, "fallback answer")
    assert_equal(primary.calls, 3)
    assert_equal(fallback.calls, 1)
    -- 1s * (1 - 0.5), then 2s * (1 + 0.5).
    assert_equal(sleeps[1], 500)
    assert_equal(sleeps[2], 3000)
    assert_equal(retries[1][1], 1)
    assert_equal(retries[2][2], 3000)
end

-- Non-retryable failures do not fall back and carry attempt history.
do
    local primary = chat_provider("primary-model", function()
        error(Errors.new("upstream_http", {
            message = "bad request",
            status = 400,
            retryable = false
        }), 0)
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "must not run")
    end)
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "chat")
    local err = assert_error(function()
        provider:chat(user(), { total_timeout = 5 })
    end, "bad request")
    assert_equal(fallback.calls, 0)
    assert_equal(err.provider, "primary")
    assert_equal(err.status, 400)
    assert_equal(err.attempt_count, 1)
    assert_equal(#err.attempts, 1)
    assert_equal(err.attempts[1].provider, "primary")
    assert_equal(err.attempts[1].retryable, false)
end

-- All providers failing preserves the last structured error and history.
do
    local primary = chat_provider("primary-model", function()
        error(retryable("primary down", 503), 0)
    end)
    local fallback = chat_provider("fallback-model", function()
        error(retryable("fallback down", 429), 0)
    end)
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "chat")
    local err = assert_error(function()
        provider:chat(user(), { total_timeout = 5 })
    end, "fallback down")
    assert_equal(err.provider, "fallback")
    assert_equal(err.status, 429)
    assert_equal(err.attempt_count, 2)
    assert_equal(#err.attempts, 2)
    assert_equal(err.attempts[1].status, 503)
    assert_equal(err.attempts[2].status, 429)
end

-- Circuit breaker opens, skips to fallback, then half-open probe closes it.
do
    local clock = 0
    local primary_healthy = false
    local primary = chat_provider("primary-model", function(self)
        if not primary_healthy then
            error(retryable("primary down"), 0)
        end
        return success(self.model, "primary recovered")
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "fallback answer")
    end)
    local provider = Resilience.wrap({
        {
            name = "primary",
            provider = primary,
            resilience = Resilience.validate({
                circuit_breaker = {
                    failure_threshold = 2,
                    reset_timeout = 10,
                    half_open_max_calls = 1
                }
            }, "chat")
        },
        { name = "fallback", provider = fallback }
    }, "chat", {
        clock = function() return clock end,
        sleep = function(milliseconds) clock = clock + milliseconds end
    })

    assert_equal(
        provider:chat(user(), { total_timeout = 30 }).message.content,
        "fallback answer"
    )
    assert_equal(
        provider:chat(user(), { total_timeout = 30 }).message.content,
        "fallback answer"
    )
    assert_equal(primary.calls, 2)
    assert_equal(provider:resilience_status()[1].circuit_state, "open")

    assert_equal(
        provider:chat(user(), { total_timeout = 30 }).message.content,
        "fallback answer"
    )
    assert_equal(primary.calls, 2, "open circuit must skip primary")

    clock = clock + 10000
    primary_healthy = true
    assert_equal(
        provider:chat(user(), { total_timeout = 30 }).message.content,
        "primary recovered"
    )
    assert_equal(primary.calls, 3)
    assert_equal(provider:resilience_status()[1].circuit_state, "closed")
    assert_equal(provider:resilience_status()[1].consecutive_failures, 0)
end

-- Token bucket consumes per attempt and fails over instead of blocking.
do
    local clock = 0
    local primary = chat_provider("primary-model", function(self)
        return success(self.model, "primary answer")
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "fallback answer")
    end)
    local provider = Resilience.wrap({
        {
            name = "primary",
            provider = primary,
            resilience = Resilience.validate({
                rate_limit = { requests_per_second = 1, burst = 1 }
            }, "chat")
        },
        { name = "fallback", provider = fallback }
    }, "chat", {
        clock = function() return clock end,
        sleep = function(milliseconds) clock = clock + milliseconds end
    })

    assert_equal(
        provider:chat(user(), { total_timeout = 5 }).message.content,
        "primary answer"
    )
    assert_equal(
        provider:chat(user(), { total_timeout = 5 }).message.content,
        "fallback answer"
    )
    assert_equal(primary.calls, 1)
    clock = clock + 1000
    assert_equal(
        provider:chat(user(), { total_timeout = 5 }).message.content,
        "primary answer"
    )
    assert_equal(primary.calls, 2)
end

-- A lone rate-limited provider surfaces retry_after.
do
    local clock = 0
    local primary = chat_provider("primary-model", function(self)
        return success(self.model, "primary answer")
    end)
    local provider = Resilience.wrap({
        {
            name = "primary",
            provider = primary,
            resilience = Resilience.validate({
                rate_limit = { requests_per_second = 2, burst = 1 }
            }, "chat")
        }
    }, "chat", {
        clock = function() return clock end,
        sleep = function(milliseconds) clock = clock + milliseconds end
    })
    provider:chat(user(), { total_timeout = 5 })
    local err = assert_error(function()
        provider:chat(user(), { total_timeout = 5 })
    end, "Rate limit exceeded")
    assert_equal(err.kind, "rate_limited")
    assert_equal(err.retryable, true)
    assert_equal(err.retry_after, 0.5)
    assert_equal(err.attempt_count, 0)
    assert_equal(err.attempts[1].outcome, "rejected")
end

-- Streaming falls back before the first delta, never after one.
do
    local primary = chat_provider("primary-model", function()
        error("chat must not be called", 0)
    end)
    primary.chat_stream = function(self)
        self.calls = self.calls + 1
        if self.calls == 1 then
            return {
                next = function()
                    error(retryable("stream unavailable"), 0)
                end,
                close = function() end
            }
        end
        local sent_delta = false
        return {
            next = function()
                if not sent_delta then
                    sent_delta = true
                    return { type = "delta", content = "partial" }
                end
                error(retryable("mid-stream failure"), 0)
            end,
            close = function() end
        }
    end
    local fallback = chat_provider("fallback-model", function()
        error("chat must not be called", 0)
    end)
    fallback.chat_stream = function(self)
        self.calls = self.calls + 1
        local sent = false
        return {
            next = function()
                if not sent then
                    sent = true
                    return { type = "delta", content = "fallback" }
                end
                return {
                    type = "completed",
                    response = success(self.model, "fallback")
                }
            end,
            close = function() end
        }
    end
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "chat")

    local stream = provider:chat_stream(user(), { total_timeout = 5 })
    assert_equal(stream:next().content, "fallback")
    assert_equal(stream:next().type, "completed")
    assert_equal(fallback.calls, 1)

    stream = provider:chat_stream(user(), { total_timeout = 5 })
    assert_equal(stream:next().content, "partial")
    local err = assert_error(function()
        stream:next()
    end, "mid-stream failure")
    assert_equal(err.provider, "primary")
    assert_equal(fallback.calls, 1, "mid-stream failure must not fall back")
end

-- Embedding fallback is atomic for a batch.
do
    local primary = {
        model = "primary-embedding",
        supports_worker_transport = true,
        calls = 0
    }
    function primary:embed_many()
        self.calls = self.calls + 1
        error(retryable("embedding unavailable"), 0)
    end
    local fallback = {
        model = "fallback-embedding",
        supports_worker_transport = true,
        calls = 0
    }
    function fallback:embed(input)
        self.calls = self.calls + 1
        return { vector = { #input, 1 }, model = self.model }
    end
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "embedding")
    local results = provider:embed_many({ "a", "bb" }, { total_timeout = 5 })
    assert_equal(#results, 2)
    assert_equal(results[2].model, "fallback-embedding")
    assert_equal(primary.calls, 1)
    assert_equal(fallback.calls, 2)
end

-- Per-provider timeout becomes that provider's total attempt budget.
do
    local observed_budget
    local primary = chat_provider("primary-model", function(_, _, options)
        observed_budget = options.total_timeout
        error(Errors.new("timeout", {
            message = "primary timed out",
            retryable = true
        }), 0)
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "fallback answer")
    end)
    local provider = Resilience.wrap({
        { name = "primary", provider = primary, timeout = 2 },
        { name = "fallback", provider = fallback }
    }, "chat")
    assert_equal(
        provider:chat(user(), { timeout = 10, total_timeout = 10 })
            .message.content,
        "fallback answer"
    )
    assert_equal(observed_budget, 2)
end

-- Readiness is any-provider and does not consume resilience state.
do
    local primary = chat_provider("primary-model", function(self)
        return success(self.model, "primary")
    end)
    primary.ready_async = function() return false end
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "fallback")
    end)
    fallback.ready_async = function() return true end
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "chat")
    assert_equal(provider:ready_async({ timeout = 1 }), true)
end

-- Factory configuration through the normal Runtime path with fake providers.
do
    local clock = 0
    local function sleep(milliseconds)
        clock = clock + milliseconds
    end
    local runtime = HostBootstrap({
        timeout = 30,
        chat = {
            provider = "fake",
            model = "primary-fake",
            monotonic_ms = function() return clock end,
            sleep_ms = sleep,
            script = {
                {
                    error = {
                        message = "primary unavailable",
                        kind = "upstream_http",
                        status = 503,
                        retryable = true
                    }
                },
                {
                    error = {
                        message = "primary unavailable",
                        kind = "upstream_http",
                        status = 503,
                        retryable = true
                    }
                }
            },
            resilience = {
                retry = {
                    max_attempts = 2,
                    base_delay = 0.1,
                    max_delay = 1,
                    jitter = 0
                }
            },
            fallbacks = {
                {
                    provider = "fake",
                    model = "fallback-fake",
                    monotonic_ms = function() return clock end,
                    sleep_ms = sleep,
                    script = { { content = "configured fallback" } }
                }
            }
        }
    })
    runtime:start()
    local response = runtime:chat(user())
    assert_equal(response.message.content, "configured fallback")
    assert_equal(response.model, "fallback-fake")
    assert_equal(runtime.config.chat_provider.model, "primary-fake")
    assert_equal(runtime.config.chat_provider.supports_tools, true)
    runtime:stop()
end

-- Invalid resilience configuration fails at construction.
do
    assert_error(function()
        Resilience.validate({ retry = { jitter = 2 } }, "chat")
    end, "jitter")
    assert_error(function()
        Resilience.validate({ unknown = {} }, "chat")
    end, "unsupported option")
    assert_error(function()
        HostBootstrap({
            chat = {
                provider = "fake",
                script = { { content = "x" } },
                fallbacks = {
                    {
                        provider = "fake",
                        script = { { content = "y" } },
                        fallbacks = {
                            {
                                provider = "fake",
                                script = { { content = "z" } }
                            }
                        }
                    }
                }
            }
        })
    end, "nested fallbacks")
    assert_error(function()
        HostBootstrap({
            vector_store = {
                provider = "memory",
                resilience = {
                    retry = { max_attempts = 2 }
                }
            }
        })
    end, "only supported by chat and embedding")
end

-- Supported-option intersection preserves explicit-empty vs undeclared.
do
    local declared = chat_provider("declared", function() end)
    local undeclared = chat_provider("undeclared", function() end)
    undeclared.supported_chat_options = nil
    local empty = chat_provider("empty", function() end)
    empty.supported_chat_options = {}

    local mixed = Resilience.wrap({
        { name = "declared", provider = declared },
        { name = "undeclared", provider = undeclared }
    }, "chat")
    assert_equal(mixed.supported_chat_options.temperature, true)

    local restricted = Resilience.wrap({
        { name = "declared", provider = declared },
        { name = "empty", provider = empty }
    }, "chat")
    assert(type(restricted.supported_chat_options) == "table")
    assert(next(restricted.supported_chat_options) == nil)

    local permissive = Resilience.wrap({
        { name = "undeclared", provider = undeclared }
    }, "chat")
    assert(permissive.supported_chat_options == nil)
end

-- A deadline reached before the fallback attempt does not attribute the
-- primary failure to the fallback in the attempts history.
do
    local clock = 0
    local primary = chat_provider("primary-model", function()
        clock = clock + 6000
        error(retryable("primary timed out"), 0)
    end)
    local fallback = chat_provider("fallback-model", function(self)
        return success(self.model, "must not run")
    end)
    local provider = Resilience.wrap({
        { name = "primary", provider = primary },
        { name = "fallback", provider = fallback }
    }, "chat", {
        clock = function() return clock end,
        sleep = function() end
    })
    local err = assert_error(function()
        provider:chat(user(), { total_timeout = 5 })
    end, "primary timed out")
    assert_equal(fallback.calls, 0)
    assert_equal(#err.attempts, 1)
    assert_equal(err.attempts[1].provider, "primary")
end

-- Streaming breaker success is recorded at completion, not first delta,
-- and wrapper close is idempotent.
do
    local closes = 0
    local primary = chat_provider("primary-model", function() end)
    primary.close = function()
        closes = closes + 1
        return true
    end
    local events = {
        { type = "delta", content = "partial" },
        { type = "completed", finish_reason = "stop" }
    }
    primary.chat_stream = function()
        return {
            next = function()
                return table.remove(events, 1)
            end,
            close = function() end
        }
    end
    local provider = Resilience.wrap({
        {
            name = "primary",
            provider = primary,
            resilience = Resilience.validate({
                circuit_breaker = { failure_threshold = 1 }
            }, "chat")
        }
    }, "chat")
    local stream = provider:chat_stream(user(), { total_timeout = 5 })
    assert_equal(stream:next().type, "delta")
    assert_equal(provider:resilience_status()[1].consecutive_failures, 0)
    assert_equal(stream:next().type, "completed")
    assert_equal(provider:resilience_status()[1].circuit_state, "closed")
    provider:close()
    provider:close()
    assert_equal(closes, 1)
end

print("provider resilience tests passed")
