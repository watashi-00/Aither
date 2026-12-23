return {
    echo = {
        description = "Echoes a message with the configured prefix",
        params = {
            message = "string"
        },
        returns = {
            type = "table",
            fields = {
                message = "string",
                runtime_state = "string"
            }
        }
    }
}
