return {
    name = "example.rock-echo",
    version = "1.0.0",
    aither_api = ">=1, <2",
    entrypoint = "init",
    provides = {
        chat_provider = { "echo" }
    }
}
