local OllamaEmbeddings = require("aither.providers.ollama.embeddings")
local OllamaChat = require("aither.providers.ollama.chat")

local response_body = '{"details":{},"model_info":{}}'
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
assert(request:match("^POST /api/show HTTP/1%.1\r\n"))
assert(request:find('"model":"readiness-test-model"', 1, true))

local chat_response = '{"details":{},"model_info":{}}'
local chat_wire_response = "HTTP/1.1 200 OK\r\n"
    .. "Content-Length: " .. #chat_response .. "\r\n"
    .. "Connection: close\r\n\r\n"
    .. chat_response
local chat_request
local chat_offset = 1
local chat_transport = {
    monotonic_ms = function()
        return 0
    end,
    open_tcp = function()
        return {
            send = function(_, bytes)
                chat_request = bytes
            end,
            receive = function(_, capacity)
                if chat_offset > #chat_wire_response then
                    return nil
                end
                local last = math.min(
                    #chat_wire_response,
                    chat_offset + capacity - 1
                )
                local chunk = chat_wire_response:sub(chat_offset, last)
                chat_offset = last + 1
                return chunk
            end,
            close = function() end
        }
    end
}
local chat_provider = OllamaChat.new({
    model = "readiness-test-model",
    base_url = "http://127.0.0.1:11434",
    transport = chat_transport
})
assert(chat_provider.service_option_allowlist.temperature)
assert(not chat_provider.service_option_allowlist.tools)
assert(chat_provider:ready_async({
    timeout = 1,
    total_timeout = 1,
    _aither_transport = chat_transport
}))
assert(chat_request:match("^POST /api/show HTTP/1%.1\r\n"))
assert(chat_request:find('"model":"readiness-test-model"', 1, true))

print("Ollama readiness tests passed")
