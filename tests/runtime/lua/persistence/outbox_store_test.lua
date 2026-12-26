local Aither = require("aither")
local HostBootstrap = require("aither.host.bootstrap")
local OutboxStore = require("aither.providers.commons.outbox_store")
local MemoryVectorStore = require("aither.providers.memory.vector_store")

local function new_path()
    local path = os.tmpname()
    os.remove(path)
    os.remove(path .. ".lock")
    return path
end

local function remove_path(path)
    os.remove(path)
    os.remove(path .. ".lock")
end

local function assert_error(callback, expected)
    local ok, failure = pcall(callback)
    assert(not ok, "expected operation to fail")
    assert(tostring(failure):find(expected, 1, true), tostring(failure))
end

local session_path = new_path()
local session_backend = {
    available = false,
    fail_after_apply = true,
    applied_keys = {},
    history = {},
    tool_messages = nil
}
function session_backend:load()
    if not self.available then
        error("session backend unavailable")
    end
    return self.history
end
function session_backend:append_turn(
    session_id,
    user_message,
    assistant_message,
    options,
    tool_messages
)
    self.tool_messages = tool_messages
    if self.fail_after_apply then
        self.fail_after_apply = false
        self.applied_keys[options.idempotency_key] = true
        self.history[#self.history + 1] = user_message
        self.history[#self.history + 1] = assistant_message
        return false, "connection lost after remote apply"
    end
    if not self.available then
        error("session backend unavailable")
    end
    if self.applied_keys[options.idempotency_key] then
        return true
    end
    self.applied_keys[options.idempotency_key] = true
    self.history[#self.history + 1] = user_message
    self.history[#self.history + 1] = assistant_message
    return true
end
function session_backend:clear()
    if not self.available then
        error("session backend unavailable")
    end
    self.history = {}
end
function session_backend:delete()
    if not self.available then
        error("session backend unavailable")
    end
    self.history = {}
end

local session_store = OutboxStore.new("session", session_backend, {
    path = session_path,
    retry_base_delay = 3600,
    retry_max_delay = 7200
})
local first_lock, first_lock_error = pcall(function()
    return OutboxStore.new("session", session_backend, { path = session_path })
end)
assert(not first_lock and tostring(first_lock_error):find("already locked", 1, true))
assert(session_store:append_turn(
    "restart-session",
    { role = "user", content = "persisted locally" },
    { role = "assistant", content = "pending remotely" },
    { max_turns = 4, timeout = 2, total_timeout = 4 },
    {
        {
            role = "assistant",
            content = "",
            tool_calls = {
                { id = "call-outbox", name = "lookup", arguments = {} }
            }
        },
        { role = "tool", content = "result", tool_call_id = "call-outbox" }
    }
) == true)
assert_error(function()
    session_store:append_turn(
        "invalid-tool-session",
        { role = "user", content = "question" },
        { role = "assistant", content = "answer" },
        { max_turns = 4, timeout = 2, total_timeout = 4 },
        {
            [2] = { role = "tool", content = "sparse", tool_call_id = "call" }
        }
    )
end, "dense message array")
local session_status = session_store:status()
assert(session_status.pending == 1)
assert(session_status.failed == 1)
assert(session_status.last_error == "connection lost after remote apply")
assert(session_status.bytes <= session_status.max_bytes)
assert_error(function()
    session_store:load("restart-session", { max_turns = 4 })
end, "pending local outbox writes")
assert(session_store:retry_pending().attempted == 0)
session_store:close()

session_backend.available = true
local recovered_session_store = OutboxStore.new("session", session_backend, {
    path = session_path,
    retry_base_delay = 3600,
    retry_max_delay = 7200
})
local retry_result = recovered_session_store:retry_pending({ force = true })
assert(retry_result.attempted == 1)
assert(retry_result.delivered == 1)
assert(retry_result.remaining == 0)
assert(retry_result.last_error == nil)
assert(retry_result.last_delivered_sequence == nil)
assert(retry_result.last_delivered_result == nil)
assert(#session_backend.history == 2)
assert(#session_backend.tool_messages == 2)
assert(recovered_session_store:status().pending == 0)
assert(#recovered_session_store:load("restart-session", { max_turns = 4 }) == 2)
session_backend.available = false
assert(recovered_session_store:clear("restart-session", { timeout = 2 }))
assert(recovered_session_store:delete("restart-session", { timeout = 2 }))
assert(recovered_session_store:status().pending == 2)
session_backend.available = true
local session_mutation_retry = recovered_session_store:retry_pending({ force = true })
assert(session_mutation_retry.delivered == 2)
assert(#session_backend.history == 0)
recovered_session_store:close()
remove_path(session_path)

local full_path = new_path()
session_backend.available = false
local full_store = OutboxStore.new("session", session_backend, {
    path = full_path,
    max_bytes = 800,
    retry_base_delay = 3600,
    retry_max_delay = 7200
})
assert(full_store:append_turn(
    "full-session",
    { role = "user", content = "retain this pending operation" },
    { role = "assistant", content = "waiting for the backend" },
    { max_turns = 4, timeout = 2, total_timeout = 4 }
) == true)
assert(full_store:status().pending == 1)
local accepted, full_error = full_store:append_turn(
    "full-session",
    { role = "user", content = string.rep("x", 512) },
    { role = "assistant", content = "response" },
    { max_turns = 4, timeout = 2, total_timeout = 4 }
)
assert(accepted == false and full_error == "OUTBOX_FULL")
assert(full_store:status().pending == 1)
full_store:close()
remove_path(full_path)
session_backend.available = true

local vector_path = new_path()
local vector_backend = {
    available = false,
    entries = {}
}
function vector_backend:upsert(entries)
    if not self.available then
        error("vector backend unavailable")
    end
    for _, entry in ipairs(entries) do
        self.entries[entry.document.id] = entry
    end
end
function vector_backend:search()
    if not self.available then
        error("vector backend unavailable")
    end
    return {}
end
function vector_backend:delete(ids)
    if not self.available then
        error("vector backend unavailable")
    end
    local deleted = 0
    for _, id in ipairs(ids) do
        if self.entries[id] then
            self.entries[id] = nil
            deleted = deleted + 1
        end
    end
    return deleted
end

local vector_store = OutboxStore.new("vector", vector_backend, {
    path = vector_path,
    retry_base_delay = 3600,
    retry_max_delay = 7200
})
local vector_runtime = Aither.new({
    timeout = 2,
    vector_store = vector_store
})
vector_runtime:start()
assert(vector_store:upsert({
    {
        document = { id = "doc-1", text = "durable document" },
        vector = { 1, 0 },
        model = "test-model",
        dimensions = 2
    }
}, { timeout = 2 }) == true)
assert(vector_store:status().pending == 1)
assert_error(function()
    vector_store:search({ 1, 0 }, { limit = 1 })
end, "vector backend unavailable")
assert(vector_runtime:delete_documents({ "doc-1" }) == 0)
assert(vector_store:status().pending == 2)
vector_backend.available = true
local vector_retry = vector_runtime:retry_persistence({ force = true }).vector_store
assert(vector_retry.delivered == 2)
assert(vector_retry.remaining == 0)
assert(vector_backend.entries["doc-1"] == nil)
assert(vector_store:search({ 1, 0 }, { limit = 1 })[1] == nil)
vector_runtime:stop()
remove_path(vector_path)

local no_delete_path = new_path()
local no_delete_store = OutboxStore.new("vector", {
    upsert = function() end,
    search = function() return {} end
}, { path = no_delete_path })
assert(no_delete_store.delete == nil)
no_delete_store:close()
remove_path(no_delete_path)

local host_path = new_path()
local runtime = HostBootstrap({
    vector_store = {
        provider = "memory",
        write_policy = "outbox",
        outbox = { path = host_path }
    },
    timeout = 2
})
runtime:start()
assert(runtime.config.vector_store.supports_min_score == true)
assert(runtime:persistence_status().vector_store.pending == 0)
assert(runtime:retry_persistence().vector_store.remaining == 0)
runtime:stop()
remove_path(host_path)

-- A remote error cut inside a character, or holding raw bytes, stays persistable.
for _, case in ipairs({
    { message = string.rep("a", 1023) .. "\u{E9}", expected = string.rep("a", 1023) .. "?" },
    { message = "n\u{E3}o \xFF", expected = "n\u{E3}o ?" }
}) do
    local path = new_path()
    local store = OutboxStore.new("session", {
        load = function() return {} end,
        append_turn = function() return false, case.message end,
        clear = function() return true end,
        delete = function() return true end
    }, { path = path, retry_base_delay = 3600, retry_max_delay = 7200 })
    assert(store:append_turn(
        "utf8-error",
        { role = "user", content = "question" },
        { role = "assistant", content = "answer" },
        { max_turns = 4 }
    ) == true)
    assert(store:status().last_error == case.expected, store:status().last_error)
    store:close()
    local reopened = OutboxStore.new("session", session_backend, { path = path })
    assert(reopened:status().last_error == case.expected)
    reopened:close()
    remove_path(path)
end

-- Corrupted outbox state fails initialization explicitly, releases the
-- lock, and never silently drops or replays pending operations
-- (issue #240). After the file is repaired, the same path opens and
-- delivers the recovered operation exactly once.
do
    local corrupt_cases = {
        { "invalid JSON", '{"version":1,"kind":"sess' },
        { "invalid JSON", "" },
        { "unsupported or invalid format",
            '{"version":2,"kind":"session","next_sequence":1,'
                .. '"namespace":"x","operations":[]}' },
        { "unsupported or invalid format",
            '{"version":1,"kind":"vector","next_sequence":1,'
                .. '"namespace":"x","operations":[]}' },
        { "unsupported or invalid format", "[1,2]" },
        { "invalid session arguments",
            '{"version":1,"kind":"session","next_sequence":2,'
                .. '"namespace":"x","operations":[{"sequence":1,'
                .. '"attempts":0,"next_attempt_at":0,'
                .. '"action":"append_turn","arguments":{},'
                .. '"idempotency_key":"k"}]}' },
        { "sequence is not greater",
            '{"version":1,"kind":"session","next_sequence":1,'
                .. '"namespace":"x","operations":[{"sequence":5,'
                .. '"attempts":0,"next_attempt_at":0,"action":"clear",'
                .. '"arguments":{"session_id":"s"},'
                .. '"idempotency_key":"k"}]}' }
    }
    for _, case in ipairs(corrupt_cases) do
        local path = new_path()
        local file = assert(io.open(path, "wb"))
        file:write(case[2])
        file:close()
        assert_error(function()
            return OutboxStore.new("session", session_backend,
                { path = path })
        end, case[1])
        -- The failed initialization released the lock: a retry reaches
        -- the same corruption error instead of "already locked".
        assert_error(function()
            return OutboxStore.new("session", session_backend,
                { path = path })
        end, case[1])
        remove_path(path)
    end

    -- A valid state written over the corrupted file recovers: the
    -- pending operation is delivered once and the outbox drains.
    local path = new_path()
    local file = assert(io.open(path, "wb"))
    file:write('{"version":1,"kind":"session","next_sequence":2,'
        .. '"namespace":"recovered","operations":[{"sequence":1,'
        .. '"attempts":1,"next_attempt_at":0,"action":"append_turn",'
        .. '"arguments":{"session_id":"recovered-session",'
        .. '"user_message":{"role":"user","content":"recovered q"},'
        .. '"assistant_message":{"role":"assistant",'
        .. '"content":"recovered a"},"options":{"max_turns":4}},'
        .. '"idempotency_key":"recovered:1"}]}')
    file:close()
    session_backend.available = true
    session_backend.history = {}
    session_backend.applied_keys = {}
    local recovered = OutboxStore.new("session", session_backend,
        { path = path })
    assert(recovered:status().pending == 1)
    local delivered = recovered:retry_pending({ force = true })
    assert(delivered.delivered == 1 and delivered.remaining == 0)
    assert(#session_backend.history == 2)
    assert(recovered:retry_pending({ force = true }).delivered == 0)
    assert(#session_backend.history == 2)
    recovered:close()
    remove_path(path)
end


-- delete_matching queues through the outbox like delete, honoring
-- exclude_ids, so chunked indexing cleanup and chunk deletion keep
-- their order behind queued upserts instead of being hidden.
do
    local path = new_path()
    local remote = MemoryVectorStore.new()
    local store = OutboxStore.new("vector", remote, {
        path = path,
        retry_base_delay = 3600,
        retry_max_delay = 7200
    })
    assert(type(store.delete_matching) == "function")
    local function chunk(id, source)
        return {
            document = {
                id = id,
                text = "chunk " .. id,
                metadata = { aither_source_id = source }
            },
            vector = { 1, 0 },
            model = "test-model",
            dimensions = 2
        }
    end
    assert(store:upsert({
        chunk("doc#chunk-1", "doc"),
        chunk("doc#chunk-2", "doc"),
        chunk("other#chunk-1", "other")
    }, { timeout = 2 }) == true)
    assert(store:status().pending == 0)
    -- Synchronous delivery returns the removed count and keeps the
    -- excluded chunk.
    assert(store:delete_matching(
        { aither_source_id = "doc" },
        { timeout = 2, exclude_ids = { ["doc#chunk-2"] = true } }
    ) == 1)
    local remaining = remote:search({ 1, 0 }, {
        limit = 10, model = "test-model", dimensions = 2 })
    assert(#remaining == 2)
    assert_error(function()
        store:delete_matching(nil, { timeout = 2 })
    end, "requires a filter")
    assert_error(function()
        store:delete_matching({ ["bad.key"] = "x" }, { timeout = 2 })
    end, "metadata filter keys")
    store:close()

    -- A queued delete_matching survives reopening and delivers
    -- after the upsert queued ahead of it.
    local failing_remote = MemoryVectorStore.new()
    assert(failing_remote:upsert({
        chunk("other#chunk-1", "other")
    }) ~= false)
    local real_delete_matching = failing_remote.delete_matching
    local fail_matching = true
    failing_remote.delete_matching = function(...)
        if fail_matching then
            error("remote unavailable")
        end
        return real_delete_matching(...)
    end
    local queued = OutboxStore.new("vector", failing_remote, {
        path = path,
        retry_base_delay = 3600,
        retry_max_delay = 7200
    })
    local queued_count, queued_reason = queued:delete_matching(
        { aither_source_id = "other" }, { timeout = 2 })
    assert(queued_count == 0)
    assert(queued_reason == "queued in local outbox")
    assert(queued:status().pending == 1)
    queued:close()
    fail_matching = false
    local reopened = OutboxStore.new("vector", failing_remote, {
        path = path,
        retry_base_delay = 3600,
        retry_max_delay = 7200
    })
    assert(reopened:status().pending == 1)
    assert(reopened:retry_pending({ force = true }).delivered == 1)
    assert(#failing_remote:search({ 1, 0 }, {
        limit = 10, model = "test-model", dimensions = 2 }) == 0)
    reopened:close()
    remove_path(path)
end

print("Persistence outbox tests passed")
