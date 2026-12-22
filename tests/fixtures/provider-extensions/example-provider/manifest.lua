return {
    name = "example.provider-extension",
    version = "1.0.0",
    aither_version = "0.7.0",
    compatibility = 1,
    entrypoint = "init",
    provides = {
        chat_provider = { "example.extension-chat" },
        embedding_provider = { "example.extension-embedding" },
        vector_store = { "example.extension-vector-store" },
        session_store = { "example.extension-session-store" }
    }
}
