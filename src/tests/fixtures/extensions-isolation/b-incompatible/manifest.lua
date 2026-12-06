return {
    name = "example.failure-incompatible",
    version = "1.0.0",
    aither_api = ">=1, <2",
    requires = { "example.isolated-good >= 2.0.0" },
    entrypoint = "init"
}
