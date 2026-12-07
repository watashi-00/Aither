local JSON = require("aither.codecs.json")

local fake_state = {
    clock = 0,
    queries = {},
    migrations = {},
    session_keys = {},
    session_turns = {},
    session_rows = {
        {
            user_json = '{"role":"user","content":"stored question"}',
            assistant_json = '{"role":"assistant","content":"stored answer"}'
        }
    },
    vector_results = {
        {
            document_id = "doc-1",
            document_text = "stored document",
            metadata_json = '{"source":"test"}',
            score = 0.875
        }
    },
    vector_delete_count = 0,
    fail_query = nil,
    socket_timeouts = {},
    sockets_closed = 0,
    client_options = nil
}

package.preload["aither.transport.native"] = function()
    return {
        monotonic_ms = function()
            fake_state.clock = fake_state.clock + 1
            return fake_state.clock
        end
    }
end

local function find_parameter(parameters, index)
    return parameters[index]
end

package.preload.pgmoon = function()
    local driver = {}
    driver.new = function(options)
        fake_state.client_options = options
        local client = {
            options = options
        }
        local socket = {}
        function socket:settimeout(timeout_ms)
            self.timeout_ms = timeout_ms
            fake_state.socket_timeouts[#fake_state.socket_timeouts + 1] = timeout_ms
            return true
        end
        function socket:connect()
            self.connect_timeout_ms = self.timeout_ms
            return true
        end
        function socket:send()
            if self.timeout_ms <= 0 then
                return nil, "timeout"
            end
            return 1
        end
        function socket:receive()
            if self.timeout_ms <= 0 then
                return nil, "timeout"
            end
            return "x"
        end
        function socket:close()
            fake_state.sockets_closed = fake_state.sockets_closed + 1
            return true
        end

        client.sock = socket
        function client:settimeout(timeout_ms)
            return self.sock:settimeout(timeout_ms)
        end
        function client:connect()
            return self.sock:connect(self.options.host, self.options.port)
        end
        function client:query(statement, ...)
            local parameters = { ... }
            fake_state.queries[#fake_state.queries + 1] = {
                statement = statement,
                parameters = parameters
            }
            if fake_state.fail_query
                and statement:find(fake_state.fail_query, 1, true) then
                return nil, "simulated database failure"
            end

            local sent, send_error = self.sock:send("query")
            if not sent then
                return nil, send_error
            end
            local received, receive_error = self.sock:receive(1)
            if not received then
                return nil, receive_error
            end

            if statement:find("SELECT version FROM", 1, true) then
                local component = find_parameter(parameters, 1)
                local version = fake_state.migrations[component]
                return version and { { version = version } } or {}
            end
            if statement:find("INSERT INTO", 1, true)
                and statement:find("schema_migrations", 1, true) then
                fake_state.migrations[parameters[1]] = parameters[2]
                return { affected_rows = 1 }
            end
            if statement:find("SELECT next_turn_index FROM", 1, true) then
                return { { next_turn_index = "1" } }
            end
            if statement:find("SELECT user_message::text", 1, true) then
                return fake_state.session_rows
            end
            if statement:find("INSERT INTO", 1, true)
                and statement:find("idempotency_key", 1, true)
                and statement:find("RETURNING", 1, true) then
                local key = parameters[2]
                if fake_state.session_keys[key] then
                    return {}
                end
                fake_state.session_keys[key] = true
                return { { idempotency_key = key } }
            end
            if statement:find("INSERT INTO", 1, true)
                and statement:find("user_message", 1, true) then
                fake_state.session_turns[#fake_state.session_turns + 1] = parameters
                return { affected_rows = 1 }
            end
            if statement:find("UPDATE", 1, true)
                and statement:find("next_turn_index", 1, true) then
                return { affected_rows = 1 }
            end
            if statement:find("format_type", 1, true) then
                return { { vector_type = "vector(3)" } }
            end
            if statement:find("SELECT document_id, document_text", 1, true) then
                return fake_state.vector_results
            end
            if statement:find("DELETE FROM", 1, true)
                and statement:find("document_id", 1, true) then
                local deleted = 0
                for _, id in ipairs(parameters) do
                    if id == "doc-1" then
                        deleted = deleted + fake_state.vector_delete_count
                    end
                end
                return { affected_rows = deleted }
            end
            return true
        end
        return client
    end
    return driver
end

local SessionStore = require("aither.providers.postgres.session_store")
local VectorStore = require("aither.providers.postgres.vector_store")

local connection_options = {
    database = "aither_test",
    user = "aither_test",
    password = "never-logged",
    schema = "custom_schema"
}
local session_store = SessionStore.new(connection_options)
local loaded = session_store:load("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
assert(#loaded == 2)
assert(loaded[1].content == "stored question")
assert(loaded[2].content == "stored answer")

local user_message = { role = "user", content = "new question" }
local assistant_message = { role = "assistant", content = "new answer" }
assert(session_store:append_turn("session-123", user_message, assistant_message, {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4,
    idempotency_key = "turn-key-1"
}) == true)
local turn_count_after_first_write = #fake_state.session_turns
assert(turn_count_after_first_write == 1)
assert(session_store:append_turn("session-123", user_message, assistant_message, {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4,
    idempotency_key = "turn-key-1"
}) == true)
assert(#fake_state.session_turns == turn_count_after_first_write)
local tool_messages = {
    {
        role = "assistant",
        content = "",
        tool_calls = {
            { id = "call-1", name = "lookup", arguments = {} }
        }
    },
    { role = "tool", content = "tool result", tool_call_id = "call-1" }
}
assert(session_store:append_turn(
    "session-123",
    user_message,
    assistant_message,
    {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4,
        idempotency_key = "turn-key-2"
    },
    tool_messages
) == true)
local persisted_assistant = JSON.decode(
    fake_state.session_turns[#fake_state.session_turns][4]
)
assert(#persisted_assistant._aither_tool_messages == 2)

session_store:clear("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
local cleared_turns
for _, query in ipairs(fake_state.queries) do
    if query.statement:find("DELETE FROM", 1, true)
        and query.statement:find("aitheron_session_turns", 1, true) then
        cleared_turns = query
    end
    assert(not query.statement:find("DELETE FROM", 1, true)
        or not query.statement:find("aitheron_session_turn_keys", 1, true))
end
assert(cleared_turns ~= nil)
assert(session_store:delete("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
}) == true)
assert(session_store:close() == true)

local vector_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "embeddings",
    dimensions = 3
})
assert(vector_store:upsert({
    {
        document = {
            id = "doc-1",
            text = "stored document",
            metadata = { source = "test" }
        },
        vector = { 1, 0, 0 },
        model = "embedding-model",
        dimensions = 3
    }
}, {
    timeout = 0.25,
    total_timeout = 4
}) == true)

local search_results = vector_store:search({ 1, 0, 0 }, {
    limit = 3,
    model = "embedding-model",
    dimensions = 3,
    timeout = 0.25,
    total_timeout = 4
})
assert(#search_results == 1)
assert(search_results[1].document.id == "doc-1")
assert(search_results[1].document.metadata.source == "test")
assert(search_results[1].score == 0.875)

fake_state.vector_delete_count = 1
assert(vector_store:delete({ "doc-1", "missing" }, {
    timeout = 0.25,
    total_timeout = 4
}) == 1)
local large_delete_ids = {}
for index = 1, 1001 do
    large_delete_ids[index] = "missing-" .. index
end
assert(vector_store:delete(large_delete_ids, {
    timeout = 0.25,
    total_timeout = 4
}) == 0)
assert(vector_store:close() == true)

local idempotency_query
local vector_search_query
local vector_index_query
local vector_model_index_query
local vector_delete_queries = 0
for _, query in ipairs(fake_state.queries) do
    if query.statement:find("RETURNING idempotency_key", 1, true)
        and query.parameters[2] == "turn-key-1" then
        idempotency_query = query
    end
    if query.statement:find("SELECT document_id, document_text", 1, true) then
        vector_search_query = query
    end
    if query.statement:find("CREATE INDEX IF NOT EXISTS", 1, true) then
        vector_index_query = query
        if query.statement:find("_model_idx", 1, true) then
            vector_model_index_query = query
        end
    end
    if query.statement:find("DELETE FROM", 1, true)
        and query.statement:find("document_id", 1, true) then
        vector_delete_queries = vector_delete_queries + 1
        if query.parameters[1] == "doc-1" then
            assert(query.statement:find("IN %(%$1, %$2%)"))
            assert(query.parameters[2] == "missing")
        else
            assert(#query.parameters == 1000 or #query.parameters == 1)
        end
    end
end
assert(idempotency_query ~= nil)
assert(idempotency_query.parameters[1] == "session-123")
assert(idempotency_query.parameters[2] == "turn-key-1")
assert(vector_search_query ~= nil)
assert(vector_search_query.parameters[2] == "embedding-model")
assert(vector_search_query.parameters[3] == 3)
assert(vector_delete_queries == 3)
assert(vector_search_query.statement:find(
    "WITH filtered_documents AS MATERIALIZED",
    1,
    true
))
assert(vector_search_query.statement:find("WHERE embedding_model = $2", 1, true))
assert(vector_index_query ~= nil)
assert(vector_index_query.statement:find(
    'CREATE INDEX IF NOT EXISTS "custom_schema".',
    1,
    true
) == nil)
assert(vector_index_query.statement:find(
    'ON "custom_schema"."embeddings"',
    1,
    true
) ~= nil)
assert(vector_model_index_query ~= nil)
assert(vector_model_index_query.statement:find(
    "(embedding_model, dimensions)",
    1,
    true
))
assert(fake_state.socket_timeouts[1] == 250)
assert(fake_state.sockets_closed > 0)

local tls_store = SessionStore.new({
    database = "aither_test",
    user = "aither_test",
    host = "postgres.example.test",
    ssl = true
})
tls_store:load("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
assert(fake_state.client_options.ssl == true)
assert(fake_state.client_options.ssl_required == true)
assert(fake_state.client_options.luasec_opts.verify == "peer")
assert(fake_state.client_options.luasec_opts.host == "postgres.example.test")

local dimension_ok, dimension_error = pcall(function()
    VectorStore.new({
        database = "aither_test",
        user = "aither_test",
        dimensions = 2001
    })
end)
assert(not dimension_ok)
assert(tostring(dimension_error):find("must not exceed", 1, true))

local mismatch_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "dimension_mismatch",
    dimensions = 4
})
local mismatch_ok, mismatch_error = pcall(function()
    mismatch_store:search({ 1, 0, 0, 0 }, {
        limit = 1,
        model = "embedding-model",
        dimensions = 4,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not mismatch_ok)
assert(tostring(mismatch_error):find("different embedding dimension", 1, true))

local zero_vector_ok, zero_vector_error = pcall(function()
    vector_store:upsert({
        {
            document = { id = "zero", text = "zero vector" },
            vector = { 0, 0, 0 },
            model = "embedding-model",
            dimensions = 3
        }
    }, {
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not zero_vector_ok)
assert(tostring(zero_vector_error):find("zero vectors", 1, true))

fake_state.fail_query = "SELECT user_message::text"
local failure_ok, failure = pcall(function()
    session_store:load("session-123", {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not failure_ok)
assert(tostring(failure):find("simulated database failure", 1, true))
fake_state.fail_query = nil

local migrations_before_failure = fake_state.sockets_closed
local migration_store = SessionStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    sessions_table = "migration_sessions",
    turns_table = "migration_turns",
    turn_keys_table = "migration_keys"
})
fake_state.fail_query = 'CREATE TABLE IF NOT EXISTS "custom_schema"."migration_sessions"'
local migration_ok, migration_error = pcall(function()
    migration_store:load("session-123", {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not migration_ok)
assert(tostring(migration_error):find("simulated database failure", 1, true))
assert(fake_state.sockets_closed == migrations_before_failure + 1)
fake_state.fail_query = nil

local timeout_store = SessionStore.new(connection_options)
fake_state.clock = 0
fake_state.socket_timeouts = {}
local timeout_ok, timeout_error = pcall(function()
    timeout_store:load("session-123", {
        max_turns = 2,
        timeout = 1,
        total_timeout = 0.002
    })
end)
assert(not timeout_ok)
assert(tostring(timeout_error):find("total timeout exceeded", 1, true))

print("PostgreSQL store adapter tests passed")
