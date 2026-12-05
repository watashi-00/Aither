local Aither = require("aither")
local OllamaChat = require("aither.providers.ollama_chat")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

return Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 90,
    chat_provider = OllamaChat.new({
        mode = "local",
        model = os.getenv("AITHER_CHAT_MODEL") or "llama3.2:latest"
    }),
    embedding_provider = OllamaEmbeddings.new({
        mode = "local",
        model = os.getenv("AITHER_EMBEDDING_MODEL") or "nomic-embed-text:latest"
    })
})
