return {
    initialize = function(runtime, config)
        return {
            greet_via_base = function(arguments)
                local result = runtime:invoke_extension(
                    "example.typed-base",
                    "greet",
                    { name = arguments.name, excited = true }
                )
                return { greeting = result.greeting }
            end
        }
    end
}
