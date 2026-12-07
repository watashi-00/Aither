local Aither = require("aither")
local OllamaEmbeddings = require("aither.providers.ollama.embeddings")

local model = arg[1]
if type(model) ~= "string" or model == "" then
    error("Usage: lua examples/runtime/providers/ollama/native_transport_ollama.lua <model> [text]", 0)
end

local input = arg[2] or "Aither native transport smoke test"
local runtime = Aither.new({
    debug = false,
    timeout = 90,
    embedding_provider = OllamaEmbeddings.new({
        mode = "local",
        model = model
    })
})

runtime:start()
local ok, result = pcall(runtime.embed, runtime, input)
runtime:stop()
if not ok then
    error(result, 0)
end

print(string.format(
    "Lua/native transport smoke test passed for model %s (%d dimensions)",
    result.model,
    result.dimensions
))
