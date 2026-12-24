return {
    ping = {
        description = "Answers without the extension ever loading",
        params = { count = { type = "integer", min = 0 } },
        returns = { type = "table", fields = { pong = "boolean" } }
    }
}
