local SessionStore = require("aither.providers.postgres.session_store")
local VectorStore = require("aither.providers.postgres.vector_store")

local password = os.getenv("AITHER_PG_PASSWORD")
if type(password) ~= "string" or password == "" then
    error("Set AITHER_PG_PASSWORD before running the PostgreSQL adapter test", 0)
end

math.randomseed(os.time() + math.floor(os.clock() * 1000000))
local suffix = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local ssl = os.getenv("AITHER_PG_SSL") == "true"
local connection_options = {
    host = os.getenv("AITHER_PG_HOST") or "127.0.0.1",
    port = tonumber(os.getenv("AITHER_PG_PORT")) or 55439,
    database = os.getenv("AITHER_PG_DATABASE") or "aither_poc",
    user = os.getenv("AITHER_PG_USER") or "aither",
    password = password,
    schema = "aither_adapter_test",
    ssl = ssl,
    ssl_verify = ssl,
    ssl_ca_file = os.getenv("AITHER_PG_SSL_CA_FILE")
}

local session_id = "adapter-session-" .. suffix
local session_options = {
    max_turns = 2,
    timeout = 5,
    total_timeout = 15
}

local session_store = SessionStore.new(connection_options)
assert(session_store:load(session_id, session_options)[1] == nil)
assert(session_store:append_turn(
    session_id,
    { role = "user", content = "persisted question" },
    { role = "assistant", content = "persisted answer" },
    {
        max_turns = session_options.max_turns,
        timeout = session_options.timeout,
        total_timeout = session_options.total_timeout,
        idempotency_key = "turn-" .. suffix
    }
) == true)
assert(session_store:close() == true)

session_store = SessionStore.new(connection_options)
local loaded = session_store:load(session_id, session_options)
assert(#loaded == 2)
assert(loaded[1].content == "persisted question")
assert(loaded[2].content == "persisted answer")
assert(session_store:append_turn(
    session_id,
    { role = "user", content = "persisted question" },
    { role = "assistant", content = "persisted answer" },
    {
        max_turns = session_options.max_turns,
        timeout = session_options.timeout,
        total_timeout = session_options.total_timeout,
        idempotency_key = "turn-" .. suffix
    }
) == true)
assert(#session_store:load(session_id, session_options) == 2)
session_store:clear(session_id, session_options)
assert(#session_store:load(session_id, session_options) == 0)
assert(session_store:append_turn(
    session_id,
    { role = "user", content = "persisted question" },
    { role = "assistant", content = "persisted answer" },
    {
        max_turns = session_options.max_turns,
        timeout = session_options.timeout,
        total_timeout = session_options.total_timeout,
        idempotency_key = "turn-" .. suffix
    }
) == true)
assert(#session_store:load(session_id, session_options) == 0)
session_store:delete(session_id, session_options)
assert(session_store:close() == true)

local document_id = "adapter-document-" .. suffix
local vector_options = {
    schema = connection_options.schema,
    table_name = "adapter_vector_documents",
    dimensions = 3,
    host = connection_options.host,
    port = connection_options.port,
    database = connection_options.database,
    user = connection_options.user,
    password = connection_options.password,
    ssl = connection_options.ssl,
    ssl_verify = connection_options.ssl_verify,
    ssl_ca_file = connection_options.ssl_ca_file
}
local vector_store = VectorStore.new(vector_options)
assert(vector_store:upsert({
    {
        document = {
            id = document_id,
            text = "persisted vector document",
            metadata = { source = "adapter-integration" }
        },
        vector = { 1, 0, 0 },
        model = "adapter-test-model",
        dimensions = 3
    }
}, {
    timeout = 5,
    total_timeout = 15
}) == true)
assert(vector_store:close() == true)

vector_store = VectorStore.new(vector_options)
local results = vector_store:search({ 1, 0, 0 }, {
    limit = 5,
    model = "adapter-test-model",
    dimensions = 3,
    timeout = 5,
    total_timeout = 15
})
assert(#results == 1)
assert(results[1].document.id == document_id)
assert(results[1].document.metadata.source == "adapter-integration")
assert(vector_store:delete({ document_id }, {
    timeout = 5,
    total_timeout = 15
}) == 1)
assert(vector_store:close() == true)

print("PostgreSQL adapter integration tests passed")
