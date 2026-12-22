return {
    name = "example.dependency-dependent",
    version = "1.0.0",
    aither_version = "0.7.0",
    compatibility = 1,
    requires = { "example.dependency-base >= 1.0.0" },
    entrypoint = "init"
}
