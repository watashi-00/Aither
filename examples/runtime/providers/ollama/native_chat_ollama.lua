local Aither = require("aither")
local OllamaChat = require("aither.providers.ollama.chat")

local model = arg[1]
if type(model) ~= "string" or model == "" then
    error("Usage: lua examples/runtime/providers/ollama/native_chat_ollama.lua <model> [message]", 0)
end

local input = arg[2] or "Reply with a short greeting."
local runtime = Aither.new({
    debug = false,
    timeout = 90,
    chat_provider = OllamaChat.new({
        mode = "local",
        model = model
    })
})

runtime:start()
local ok, result = pcall(runtime.chat, runtime, {
    { role = "user", content = input }
})
runtime:stop()
if not ok then
    error(result, 0)
end

print(result.message.content)
print(string.format(
    "Ollama chat smoke test passed for model %s (finish reason: %s)",
    result.model,
    result.finish_reason or "unknown"
))
