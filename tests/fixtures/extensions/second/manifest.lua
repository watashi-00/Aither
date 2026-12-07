return {
    name = "example.test-second",
    version = "1.0.0",
    aither_api = ">=1, <2",
    requires = {},
    provides = {
        test_capability = { "example.test-second" }
    },
    entrypoint = "init"
}
