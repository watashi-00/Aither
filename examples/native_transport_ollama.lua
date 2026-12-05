local Transport = require("aither.transport.native")

local model = arg[1]
if type(model) ~= "string" or model == "" then
    error("Usage: lua examples/native_transport_ollama.lua <model> [text]", 0)
end

local input = arg[2] or "Aither native transport smoke test"

local function json_string(value)
    local escaped = value:gsub('[%z\1-\31\\"]', function(character)
        local replacements = {
            ['"'] = '\\"',
            ["\\"] = "\\\\",
            ["\b"] = "\\b",
            ["\f"] = "\\f",
            ["\n"] = "\\n",
            ["\r"] = "\\r",
            ["\t"] = "\\t"
        }
        return replacements[character] or string.format("\\u%04x", string.byte(character))
    end)

    return '"' .. escaped .. '"'
end

local body = '{"model":'
    .. json_string(model)
    .. ',"input":'
    .. json_string(input)
    .. '}'

local request = string.format(
    "POST /api/embed HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:11434\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: %d\r\n"
        .. "Connection: close\r\n"
        .. "\r\n"
        .. "%s",
    #body,
    body
)

local channel = Transport.open_tcp("127.0.0.1", 11434, 90000)
channel:send(request)

local chunks = {}
while true do
    local chunk = channel:receive(8192, 90000)
    if chunk == nil then
        break
    end
    chunks[#chunks + 1] = chunk
end

channel:close()

local response = table.concat(chunks)
assert(response:find(" 200 ", 1, true), "Ollama did not return HTTP 200")
assert(response:find(model, 1, true), "Ollama response did not include the requested model")
assert(response:find('"embeddings"', 1, true), "Ollama response did not contain embeddings")

print(string.format(
    "Lua/native transport smoke test passed for model %s (%d response bytes)",
    model,
    #response
))
