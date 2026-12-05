local Aither = require("aither")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local provider = {
    embed = function(_, input, options)
        assert(input == "hello")
        assert(options.timeout == 3)
        return {
            vector = { 0.1, 0.2, 0.3 },
            model = "fake-embeddings-v1"
        }
    end
}

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 3,
    embedding_provider = provider
})

assert(runtime:status() == "CREATED")
assert_error(function() runtime:embed("hello") end, "RUNNING")

runtime:start()
assert(runtime:status() == "RUNNING")

local result = runtime:embed("hello")
assert(result.model == "fake-embeddings-v1")
assert(result.dimensions == 3)
assert(#result.vector == 3)

assert_error(function() runtime:embed("  ") end, "non-empty string")

runtime:stop()
assert(runtime:status() == "STOPPED")
assert_error(function() runtime:embed("hello") end, "RUNNING")

local no_provider = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 1
})
no_provider:start()
assert_error(function() no_provider:embed("hello") end, "No embedding provider")

assert_error(function()
    Aither.new({ max_agents = 0, debug = false, timeout = 1 })
end, "max_agents")

local invalid_provider = {
    embed = function()
        return {
            vector = { 0.1, [3] = 0.3 },
            model = "invalid-vector"
        }
    end
}
local invalid_runtime = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 1,
    embedding_provider = invalid_provider
})
invalid_runtime:start()
assert_error(function() invalid_runtime:embed("hello") end, "invalid vector shape")

local captured_request
local http_client = {
    post_json = function(_, url, body, options)
        captured_request = {
            url = url,
            body = body,
            options = options
        }
        return {
            status = 200,
            body = {
                model = body.model,
                embeddings = { { 0.4, -0.2, 0.8 } }
            }
        }
    end
}
local ollama_provider = OllamaEmbeddings.new({
    model = "nomic-embed-text:latest",
    base_url = "http://127.0.0.1:11434/",
    http_client = http_client
})
local ollama_runtime = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 8,
    embedding_provider = ollama_provider
})
ollama_runtime:start()

local ollama_result = ollama_runtime:embed("Aither provider test")
assert(ollama_result.model == "nomic-embed-text:latest")
assert(ollama_result.dimensions == 3)
assert(captured_request.url == "http://127.0.0.1:11434/api/embed")
assert(captured_request.body.model == "nomic-embed-text:latest")
assert(captured_request.body.input == "Aither provider test")
assert(captured_request.options.timeout == 8)
assert(captured_request.options.headers == nil)

assert_error(function()
    OllamaEmbeddings.new({
        mode = "cloud",
        model = "cloud-embedding-model",
        http_client = http_client
    })
end, "requires an api_key")

assert_error(function()
    OllamaEmbeddings.new({
        mode = "cloud",
        model = "cloud-embedding-model",
        api_key = "test-cloud-key",
        base_url = "http://ollama.example.com",
        http_client = http_client
    })
end, "must use HTTPS")

assert_error(function()
    OllamaEmbeddings.new({
        mode = "local",
        model = "local-embedding-model",
        api_key = "test-local-key",
        base_url = "http://ollama.example.com",
        http_client = http_client
    })
end, "requires HTTPS")

local cloud_request
local cloud_provider = OllamaEmbeddings.new({
    mode = "cloud",
    model = "cloud-embedding-model",
    api_key = "test-cloud-key",
    http_client = {
        post_json = function(_, url, body, options)
            cloud_request = {
                url = url,
                body = body,
                options = options
            }
            return {
                status = 200,
                body = {
                    model = body.model,
                    embeddings = { { 0.6, 0.7 } }
                }
            }
        end
    }
})
local cloud_result = cloud_provider:embed("Cloud embedding test", { timeout = 12 })
assert(cloud_result.model == "cloud-embedding-model")
assert(cloud_request.url == "https://ollama.com/api/embed")
assert(cloud_request.options.timeout == 12)
assert(cloud_request.options.headers.Authorization == "Bearer test-cloud-key")

local local_auth_request
local local_auth_provider = OllamaEmbeddings.new({
    mode = "local",
    model = "nomic-embed-text:latest",
    api_key = "test-local-key",
    http_client = {
        post_json = function(_, url, body, options)
            local_auth_request = { url = url, options = options }
            return {
                status = 200,
                body = {
                    model = body.model,
                    embeddings = { { 0.1 } }
                }
            }
        end
    }
})
local_auth_provider:embed("Local auth test", {})
assert(local_auth_request.url == "http://127.0.0.1:11434/api/embed")
assert(local_auth_request.options.headers.Authorization == "Bearer test-local-key")

local unavailable_ollama = OllamaEmbeddings.new({
    model = "missing-model",
    http_client = {
        post_json = function()
            return {
                status = 404,
                body = { error = "model not found" }
            }
        end
    }
})
local unavailable_runtime = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 1,
    embedding_provider = unavailable_ollama
})
unavailable_runtime:start()
assert_error(function()
    unavailable_runtime:embed("hello")
end, "model not found")

print("runtime tests passed")

