return {
    name = "example.failure-incompatible",
    version = "1.0.0",
    aither_version = "0.7.0",
    compatibility = 1,
    requires = { "example.isolated-good >= 2.0.0" },
    entrypoint = "init"
}
