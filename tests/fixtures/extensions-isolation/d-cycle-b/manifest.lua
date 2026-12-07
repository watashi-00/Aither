return {
    name = "example.cycle-b",
    version = "1.0.0",
    aither_api = ">=1, <2",
    requires = { "example.cycle-a" },
    entrypoint = "init"
}
