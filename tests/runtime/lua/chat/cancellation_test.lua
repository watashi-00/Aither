-- Cancellation boundaries for chat calls and retry backoff.
--
-- A custom provider that ignores its options cannot be interrupted
-- mid-call, so these tests pin the explicit outcome instead: the
-- result produced after cancellation or the total deadline is
-- discarded with a structured error, and worker-transport backoff
-- (options carrying only `_aither_transport`) stops between slices
-- instead of sleeping through the whole delay.
local Aither = require("aither")
local Cancellation = require("aither.transport.cancellation")
local Errors = require("aither.errors")
local Resilience = require("aither.providers.commons.resilience")

local function assert_kind(kind, callback)
    local ok, err = pcall(callback)
    assert(not ok, "expected a " .. kind .. " error, got success")
    assert(type(err) == "table" and err.kind == kind,
        "expected kind=" .. kind .. ", got " .. tostring(
            type(err) == "table" and err.kind or err))
    return err
end

local function flag()
    local state = { cancelled = false }
    return state, function()
        return state.cancelled
    end
end

local function user()
    return { { role = "user", content = "hi" } }
end

-- Worker backoff: options carry only the transport predicate, as
-- scheduled executions and service calls build them. The sleep must
-- slice and stop as soon as the predicate flips.
do
    local state, is_cancelled = flag()
    local slept = 0
    assert_kind("cancelled", function()
        Cancellation.sleep(
            { _aither_transport = { is_cancelled = is_cancelled } },
            "custom", 1000, function(ms)
                slept = slept + ms
                state.cancelled = true
            end)
    end)
    assert(slept == 10, slept)
end

-- Resilience backoff on a worker transport: cancelling during the
-- delay prevents the next attempt and any fallback.
do
    local state, is_cancelled = flag()
    local attempts = 0
    local slept = 0
    local provider = {
        model = "custom",
        chat = function()
            attempts = attempts + 1
            error(Errors.new("provider", {
                provider = "custom",
                message = "boom",
                retryable = true
            }), 0)
        end
    }
    local wrapper = Resilience.wrap({
        {
            name = "custom",
            provider = provider,
            resilience = Resilience.validate({ retry = {
                max_attempts = 3,
                base_delay = 1,
                max_delay = 30,
                jitter = 0
            } }, "chat")
        }
    }, "chat", {
        clock = function() return 0 end,
        sleep = function(ms)
            slept = slept + ms
            state.cancelled = true
        end,
        random = function() return 0.5 end
    })
    assert_kind("cancelled", function()
        return wrapper:chat(user(), {
            _aither_transport = { is_cancelled = is_cancelled }
        })
    end)
    assert(attempts == 1, attempts)
    assert(slept == 10, slept)
end

-- A resilience attempt that succeeds after cancellation is discarded,
-- and the custom provider received the predicate option derived from
-- the transport.
do
    local state, is_cancelled = flag()
    local saw_predicate = false
    local provider = {
        model = "custom",
        chat = function(_, _, options)
            saw_predicate = options._aither_is_cancelled == is_cancelled
            state.cancelled = true
            return {
                model = "custom",
                message = { role = "assistant", content = "late" }
            }
        end
    }
    local wrapper = Resilience.wrap({
        { name = "custom", provider = provider }
    }, "chat", {
        clock = function() return 0 end,
        sleep = function() end,
        random = function() return 0.5 end
    })
    assert_kind("cancelled", function()
        return wrapper:chat(user(), {
            _aither_transport = { is_cancelled = is_cancelled }
        })
    end)
    assert(saw_predicate)
end

-- A resilience stream event produced after cancellation is discarded
-- and the source is closed.
do
    local state, is_cancelled = flag()
    local closed = false
    local provider = {
        model = "custom",
        chat_stream = function()
            return {
                next = function()
                    state.cancelled = true
                    return { type = "delta", content = "late" }
                end,
                close = function()
                    closed = true
                end
            }
        end
    }
    local wrapper = Resilience.wrap({
        { name = "custom", provider = provider }
    }, "chat", {
        clock = function() return 0 end,
        sleep = function() end,
        random = function() return 0.5 end
    })
    assert_kind("cancelled", function()
        local stream = wrapper:chat_stream(user(), {
            _aither_transport = { is_cancelled = is_cancelled }
        })
        return stream:next()
    end)
    assert(closed)
end

-- Plain chat through the Runtime: a custom provider ignoring its
-- options returns success after the cancel and is discarded.
do
    local state, is_cancelled = flag()
    local runtime = Aither.new({
        timeout = 3,
        total_timeout = 3,
        chat_provider = {
            chat = function()
                state.cancelled = true
                return {
                    model = "custom",
                    message = { role = "assistant", content = "late" }
                }
            end
        }
    })
    runtime:start()
    assert_kind("cancelled", function()
        return runtime:chat(user(), {
            _aither_is_cancelled = is_cancelled
        })
    end)
    runtime:stop()
end

-- Plain chat returning after its total timeout is an explicit
-- timeout, measured on the transport clock the call carries.
do
    local now_ms = 0
    local runtime = Aither.new({
        timeout = 3,
        total_timeout = 3,
        chat_provider = {
            chat = function()
                now_ms = now_ms + 4000
                return {
                    model = "custom",
                    message = { role = "assistant", content = "late" }
                }
            end
        }
    })
    runtime:start()
    assert_kind("timeout", function()
        return runtime:chat(user(), {
            _aither_transport = {
                monotonic_ms = function() return now_ms end,
                is_cancelled = function() return false end
            }
        })
    end)
    runtime:stop()
end

-- A custom stream completing after cancellation delivers no event and
-- is closed at the boundary.
do
    local state, is_cancelled = flag()
    local closed = false
    local runtime = Aither.new({
        timeout = 3,
        total_timeout = 3,
        chat_provider = {
            chat = function()
                return {
                    model = "custom",
                    message = { role = "assistant", content = "x" }
                }
            end,
            chat_stream = function()
                return {
                    next = function()
                        state.cancelled = true
                        return {
                            type = "completed",
                            response = {
                                model = "custom",
                                message = {
                                    role = "assistant",
                                    content = "late"
                                }
                            }
                        }
                    end,
                    close = function()
                        closed = true
                    end
                }
            end
        }
    })
    runtime:start()
    local stream = runtime:chat_stream(user(), {
        _aither_is_cancelled = is_cancelled
    })
    assert_kind("cancelled", function()
        return stream:next()
    end)
    assert(closed)
    runtime:stop()
end

-- A Lua tool handler is interrupted by cancellation through the same
-- instruction hook that enforces its timeout, and the turn ends
-- cancelled instead of recording a tool failure and calling the
-- provider again.
do
    local state, is_cancelled = flag()
    local provider_calls = 0
    local runtime = Aither.new({
        timeout = 30,
        total_timeout = 30,
        tools = { allow = { "spin" } },
        chat_provider = {
            supports_tools = true,
            chat = function()
                provider_calls = provider_calls + 1
                return {
                    model = "custom",
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            {
                                id = "call-1",
                                name = "spin",
                                arguments = {}
                            }
                        }
                    }
                }
            end
        }
    })
    runtime:register_tool({
        name = "spin",
        description = "Spin until cancelled",
        input_schema = { type = "object", properties = {} },
        timeout = 60000,
        handler = function()
            state.cancelled = true
            local total = 0
            for index = 1, 1000000 do
                total = total + index
            end
            return tostring(total)
        end
    })
    runtime:start()
    assert_kind("cancelled", function()
        return runtime:chat(user(), {
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(provider_calls == 1, provider_calls)
    runtime:stop()
end

-- An agent run cancelled during the provider call stops with an
-- explicit cancelled stop reason instead of a provider error.
do
    local state, is_cancelled = flag()
    local runtime = Aither.new({
        timeout = 30,
        total_timeout = 30,
        chat_provider = {
            chat = function()
                state.cancelled = true
                return {
                    model = "custom",
                    message = { role = "assistant", content = "late" }
                }
            end
        }
    })
    runtime:start()
    local result = runtime:run_agent(user(), {
        _aither_is_cancelled = is_cancelled
    })
    assert(result.stop_reason == "cancelled", result.stop_reason)
    assert(result.error and result.error.code == "cancelled")
    runtime:stop()
end

-- Scheduled execution in retry backoff: the sleep yields the execution
-- coroutine in slices, so poll returns, the host cancel is processed,
-- and the backoff stops instead of blocking the owner thread for the
-- whole delay.
do
    local after_sleep = false
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 1,
        timeout = 30,
        total_timeout = 30,
        concurrency = { max_in_flight = 1, max_queued = 0 },
        chat_provider = {
            supports_worker_transport = true,
            chat = function()
                error("synchronous chat must not run")
            end,
            chat_stream = function(_, _, options)
                return {
                    next = function()
                        Cancellation.sleep(options, "custom", 5000,
                            function()
                                error("backoff must yield, not block")
                            end)
                        after_sleep = true
                        return {
                            type = "completed",
                            response = {
                                model = "custom",
                                message = {
                                    role = "assistant",
                                    content = "late"
                                }
                            }
                        }
                    end,
                    close = function() end
                }
            end
        }
    })
    runtime:start()
    local aitheron_id = runtime:create_aitheron({ name = "backoff" })
    local execution_id = assert(runtime:submit_aitheron_chat_stream(
        aitheron_id, { role = "user", content = "hi" }))
    runtime:poll_executions()
    assert(runtime:cancel_execution(execution_id))
    local events = runtime:poll_executions()
    assert(not after_sleep)
    local terminal = nil
    for _, event in ipairs(events.stream_events) do
        if event.id == execution_id then
            terminal = event
        end
    end
    assert(terminal and terminal.type == "cancelled",
        terminal and terminal.type)
    runtime:stop()
end

print("chat cancellation tests passed")
