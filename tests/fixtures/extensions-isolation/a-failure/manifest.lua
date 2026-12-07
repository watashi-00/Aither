return {
    name = "example.failure-isolated",
    version = "1.0.0",
    aither_api = ">=1, <2",
    requires = { "example.missing >= 1.0.0" },
    entrypoint = "init"
}
