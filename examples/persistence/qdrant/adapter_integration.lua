local HTTP = require("aither.protocols.http")
local QdrantVectorStore = require("aither.providers.qdrant_vector_store")
local Socket = require("socket")

math.randomseed(os.time() + math.floor(os.clock() * 1000000))
local suffix = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local base_url = os.getenv("AITHER_QDRANT_URL") or "http://127.0.0.1:6334"
local api_key = os.getenv("AITHER_QDRANT_API_KEY")
local collection = "aither-test-" .. suffix

local function new_transport()
    local transport = {}

    function transport.monotonic_ms()
        return math.floor(Socket.gettime() * 1000)
    end

    local function open_channel(host, port, timeout_ms, use_tls)
        local client, create_error = Socket.tcp()
        if not client then
            error("Unable to create Qdrant test socket: " .. tostring(create_error), 0)
        end
        client:settimeout(timeout_ms / 1000)
        local connected, connect_error = client:connect(host, port)
        if not connected then
            client:close()
            error("Unable to connect to Qdrant: " .. tostring(connect_error), 0)
        end
        if use_tls then
            local SSL = require("ssl")
            local tls_socket, wrap_error = SSL.wrap(client, {
                mode = "client",
                protocol = "any",
                verify = "peer",
                host = host,
                cafile = os.getenv("AITHER_QDRANT_CA_FILE"),
                options = "all"
            })
            if not tls_socket then
                client:close()
                error("Unable to initialize Qdrant TLS: " .. tostring(wrap_error), 0)
            end
            tls_socket:settimeout(timeout_ms / 1000)
            local handshake, handshake_error = tls_socket:dohandshake()
            if not handshake then
                tls_socket:close()
                error("Qdrant TLS handshake failed: " .. tostring(handshake_error), 0)
            end
            client = tls_socket
        end

        local channel = {}
        function channel:send(bytes, operation_timeout_ms)
            client:settimeout(operation_timeout_ms / 1000)
            local offset = 1
            while offset <= #bytes do
                local sent, send_error, partial = client:send(bytes, offset)
                if sent then
                    offset = sent + 1
                elseif partial and partial >= offset then
                    offset = partial + 1
                else
                    error("Qdrant test socket send failed: " .. tostring(send_error), 0)
                end
            end
        end

        function channel:receive(capacity, operation_timeout_ms)
            client:settimeout(operation_timeout_ms / 1000)
            local chunk, receive_error, partial = client:receive(capacity)
            if chunk then
                return chunk
            end
            if partial and #partial > 0 then
                return partial
            end
            if receive_error == "closed" then
                return nil
            end
            error("Qdrant test socket receive failed: " .. tostring(receive_error), 0)
        end

        function channel:close()
            client:close()
        end

        return channel
    end

    function transport.open_tcp(host, port, timeout_ms)
        return open_channel(host, port, timeout_ms, false)
    end

    function transport.open_tls(host, port, timeout_ms)
        return open_channel(host, port, timeout_ms, true)
    end

    return transport
end

local transport = new_transport()
local timeout_options = {
    timeout = 5,
    total_timeout = 15
}
local store_options = {
    base_url = base_url,
    api_key = api_key,
    collection = collection,
    dimensions = 3,
    transport = transport
}

local function run_adapter_checks()
    local store = QdrantVectorStore.new(store_options)
    assert(store:upsert({
        {
            document = {
                id = "integration-first",
                text = "first Qdrant document",
                metadata = { source = "integration" }
            },
            vector = { 1, 0, 0 },
            model = "qdrant-integration-model",
            dimensions = 3
        },
        {
            document = {
                id = "integration-second",
                text = "second Qdrant document",
                metadata = { source = "integration" }
            },
            vector = { 0, 1, 0 },
            model = "qdrant-integration-model",
            dimensions = 3
        }
    }, timeout_options) == true)
    assert(store:close() == true)

    store = QdrantVectorStore.new(store_options)
    local results = store:search({ 1, 0, 0 }, {
        limit = 2,
        model = "qdrant-integration-model",
        dimensions = 3,
        timeout = timeout_options.timeout,
        total_timeout = timeout_options.total_timeout
    })
    assert(#results == 2)
    assert(results[1].document.id == "integration-first")
    assert(results[1].document.text == "first Qdrant document")
    assert(results[1].document.metadata.source == "integration")

    assert(store:upsert({
        {
            document = {
                id = "integration-first",
                text = "updated Qdrant document",
                metadata = { source = "integration", updated = true }
            },
            vector = { 1, 0, 0 },
            model = "qdrant-integration-model",
            dimensions = 3
        }
    }, timeout_options) == true)
    results = store:search({ 1, 0, 0 }, {
        limit = 2,
        model = "qdrant-integration-model",
        dimensions = 3,
        timeout = timeout_options.timeout,
        total_timeout = timeout_options.total_timeout
    })
    assert(#results == 2)
    assert(results[1].document.text == "updated Qdrant document")
    assert(results[1].document.metadata.updated == true)

    assert(store:delete({ "integration-first" }, timeout_options) == 1)
    assert(store:delete({ "integration-first" }, timeout_options) == 0)
    assert(store:delete({ "integration-second" }, timeout_options) == 1)
    assert(store:close() == true)
end

local checks_ok, checks_error = xpcall(run_adapter_checks, debug.traceback)
local headers = {}
if api_key then
    headers["api-key"] = api_key
end
local cleanup_ok, cleanup_result = pcall(function()
    return HTTP.request(
        transport,
        base_url .. "/collections/" .. collection,
        "DELETE",
        headers,
        "",
        {
            timeout_ms = 5000,
            total_timeout_ms = 15000
        }
    )
end)

if not checks_ok then
    if not cleanup_ok then
        error(
            tostring(checks_error) .. "; failed to clean up Qdrant collection: "
                .. tostring(cleanup_result),
            0
        )
    end
    error(checks_error, 0)
end
if not cleanup_ok then
    error("Failed to clean up Qdrant integration collection: " .. tostring(cleanup_result), 0)
end
if cleanup_result.status < 200 or cleanup_result.status >= 300 then
    error("Qdrant collection cleanup returned HTTP " .. cleanup_result.status, 0)
end

print("Qdrant adapter integration tests passed")
