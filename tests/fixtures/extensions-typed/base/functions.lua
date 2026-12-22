return {
    greet = {
        description = "Greets by name, implemented in an internal module",
        params = {
            name = "string",
            excited = { type = "boolean", optional = true }
        },
        returns = {
            type = "table",
            fields = {
                greeting = "string",
                tags = { type = "array", items = "string" }
            }
        }
    },
    mismatch = {
        description = "Returns a value that violates its declaration",
        params = {},
        returns = {
            type = "table",
            fields = {
                count = "number"
            }
        }
    }
}
