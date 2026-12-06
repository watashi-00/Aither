local Aither = require("aither")
local HostBootstrap = require("aither.host.bootstrap")
local MemorySessionStore = require("aither.providers.memory_session_store")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local function count_user_messages(messages)
    local count = 0
    for _, message in ipairs(messages) do
        if message.role == "user" then
            count = count + 1
        end
    end
    return count
end

local store = MemorySessionStore.new()
local idempotent_store = MemorySessionStore.new()
local retry_options = {
    max_turns = 2,
    idempotency_key = "turn-1"
}
local turn_user = { role = "user", content = "idempotent" }
local turn_assistant = { role = "assistant", content = "stored once" }
idempotent_store:append_turn(
    "idempotent-session",
    turn_user,
    turn_assistant,
    retry_options
)
idempotent_store:append_turn(
    "idempotent-session",
    turn_user,
    turn_assistant,
    retry_options
)
assert(#idempotent_store:load("idempotent-session", retry_options) == 2)
idempotent_store:clear("idempotent-session", retry_options)
assert(#idempotent_store:load("idempotent-session", retry_options) == 0)
idempotent_store:append_turn(
    "idempotent-session",
    turn_user,
    turn_assistant,
    retry_options
)
assert(#idempotent_store:load("idempotent-session", retry_options) == 0)

local observed_messages
local chat_provider = {
    chat = function(_, messages)
        observed_messages = messages
        return {
            message = {
                role = "assistant",
                content = tostring(count_user_messages(messages))
            },
            model = "session-store-test"
        }
    end,
    chat_stream = function()
        local events = {
            { type = "delta", content = "streamed" },
            {
                type = "completed",
                response = {
                    message = { role = "assistant", content = "streamed" },
                    model = "session-store-test"
                }
            }
        }
        local position = 0
        return {
            next = function()
                position = position + 1
                return events[position]
            end,
            close = function() end
        }
    end
}

local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    max_aitheron_history_turns = 2,
    debug = false,
    timeout = 2,
    chat_provider = chat_provider,
    session_store = store
})
runtime:start()
assert_error(function()
    runtime:create_aitheron({ name = "missing session ID" })
end, "stable session_id")

local session_id = "conversation-123"
local aitheron_id = runtime:create_aitheron({
    name = "assistant",
    session_id = session_id
})
assert_error(function()
    runtime:create_aitheron({
        name = "duplicate",
        session_id = session_id
    })
end, "already active")
assert_error(function()
    runtime:delete_aitheron_session(session_id)
end, "active Aitheron session")

assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "first"
}).message.content == "1")
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "second"
}).message.content == "2")
runtime:destroy_aitheron(aitheron_id)

aitheron_id = runtime:create_aitheron({
    name = "assistant",
    session_id = session_id
})
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "third"
}).message.content == "3")
assert(observed_messages[1].content == "first")
assert(observed_messages[3].content == "second")
runtime:destroy_aitheron(aitheron_id)
aitheron_id = runtime:create_aitheron({
    name = "assistant",
    session_id = session_id
})
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "fourth"
}).message.content == "3")
assert(observed_messages[1].content == "second")
assert(observed_messages[3].content == "third")
runtime:clear_aitheron_history(aitheron_id)
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "after clear"
}).message.content == "1")

local cancelled_stream = runtime:aitheron_chat_stream(aitheron_id, {
    role = "user",
    content = "cancelled turn"
})
cancelled_stream:close()
assert(cancelled_stream:next() == nil)

local stream = runtime:aitheron_chat_stream(aitheron_id, {
    role = "user",
    content = "streamed turn"
})
assert(stream:next().type == "delta")
assert(stream:next().type == "completed")
assert(stream:next() == nil)
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "after stream"
}).message.content == "3")

runtime:destroy_aitheron(aitheron_id)
runtime:delete_aitheron_session(session_id)
aitheron_id = runtime:create_aitheron({
    name = "assistant",
    session_id = session_id
})
assert(runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "after delete"
}).message.content == "1")
runtime:destroy_aitheron(aitheron_id)
runtime:stop()

local failing_store = {
    load = function()
        return {}
    end,
    append_turn = function()
        return false, "backend unavailable"
    end,
    clear = function() end,
    delete = function() end
}
local failure_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 2,
    chat_provider = chat_provider,
    session_store = failing_store
})
failure_runtime:start()
local failure_id = failure_runtime:create_aitheron({
    name = "failure",
    session_id = "failing-session"
})
assert_error(function()
    failure_runtime:aitheron_chat(failure_id, {
        role = "user",
        content = "must not be committed"
    })
end, "backend unavailable")
assert(#failure_runtime.aitherons.aitherons[failure_id].history == 0)
local failed_stream = failure_runtime:aitheron_chat_stream(failure_id, {
    role = "user",
    content = "stream persistence failure"
})
assert(failed_stream:next().type == "delta")
assert_error(function()
    failed_stream:next()
end, "backend unavailable")
failure_runtime:clear_aitheron_history(failure_id)
failure_runtime:destroy_aitheron(failure_id)
failure_runtime:stop()

local close_count = 0
local host_runtime = HostBootstrap({
    aitherons_enabled = true,
    session_store = { provider = "memory" },
    debug = false,
    timeout = 2
})
assert(type(host_runtime.config.session_store.load) == "function")
assert(type(host_runtime.config.session_store.append_turn) == "function")
host_runtime:start()
host_runtime:stop()

local custom_store_module_path = assert(package.searchpath(
    "tests.fixtures.custom_session_store",
    package.path
))
local custom_host_runtime = HostBootstrap({
    session_store = {
        provider = "custom",
        module_path = custom_store_module_path,
        table_name = "aitheron_sessions"
    },
    debug = false,
    timeout = 2
})
assert(custom_host_runtime.config.session_store.options.table_name == "aitheron_sessions")
assert(custom_host_runtime.config.session_store.options.module_path == nil)
custom_host_runtime:start()
custom_host_runtime:stop()

local closing_runtime = Aither.new({
    debug = false,
    timeout = 2,
    session_store = {
        load = function() return {} end,
        append_turn = function() end,
        clear = function() end,
        delete = function() end,
        close = function()
            close_count = close_count + 1
        end
    }
})
closing_runtime:start()
closing_runtime:stop()
assert(close_count == 1)

local close_failure_runtime = Aither.new({
    debug = false,
    timeout = 2,
    session_store = {
        load = function() return {} end,
        append_turn = function() end,
        clear = function() end,
        delete = function() end,
        close = function()
            return false, "close unavailable"
        end
    }
})
close_failure_runtime:start()
assert_error(function()
    close_failure_runtime:stop()
end, "SessionStore close failed: close unavailable")
assert(close_failure_runtime:status() == "STOPPED")

print("session store tests passed")
