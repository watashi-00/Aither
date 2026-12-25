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
    openai_compatible = {
        chat = "aither.providers.openai_compatible.chat",
        embedding = "aither.providers.openai_compatible.embeddings"
    },
    fake = {
        chat = "aither.providers.fake.chat",
        embedding = "aither.providers.fake.embeddings"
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
