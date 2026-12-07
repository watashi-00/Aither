return {
    name = "example.provider-extension",
    version = "1.0.0",
    aither_api = ">=1, <2",
    entrypoint = "init",
    provides = {
        chat_provider = { "example.extension-chat" },
        embedding_provider = { "example.extension-embedding" },
        vector_store = { "example.extension-vector-store" },
        session_store = { "example.extension-session-store" }
    }
}
