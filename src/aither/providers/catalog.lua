return {
    ollama = {
        chat = "aither.providers.ollama.chat",
        embedding = "aither.providers.ollama.embeddings"
    },
    openai = {
        chat = "aither.providers.openai.chat",
        embedding = "aither.providers.openai.embeddings"
    },
    anthropic = {
        chat = "aither.providers.anthropic.chat"
    },
    memory = {
        vector_store = "aither.providers.memory.vector_store",
        session_store = "aither.providers.memory.session_store"
    },
    postgres = {
        vector_store = "aither.providers.postgres.vector_store",
        session_store = "aither.providers.postgres.session_store"
    },
    qdrant = {
        vector_store = "aither.providers.qdrant.vector_store"
    }
}
