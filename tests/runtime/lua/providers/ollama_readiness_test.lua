local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

local response_body = '{"version":"0.5"}'
local response = "HTTP/1.1 200 OK\r\n"
    .. "Content-Length: " .. #response_body .. "\r\n"
    .. "Connection: close\r\n\r\n"
    .. response_body
local request
local response_offset = 1
local transport = {
    monotonic_ms = function()
        return 0
    end,
    open_tcp = function()
        return {
            send = function(_, bytes)
                request = bytes
            end,
            receive = function(_, capacity)
                if response_offset > #response then
                    return nil
                end
                local last = math.min(#response, response_offset + capacity - 1)
                local chunk = response:sub(response_offset, last)
                response_offset = last + 1
                return chunk
            end,
            close = function() end
        }
    end
}
local provider = OllamaEmbeddings.new({
    model = "readiness-test-model",
    base_url = "http://127.0.0.1:11434",
    transport = transport
})

assert(provider:ready_async({
    timeout = 1,
    total_timeout = 1,
    _aither_transport = transport
}))
assert(request:match("^GET /api/version HTTP/1%.1\r\n"))

print("Ollama readiness tests passed")
