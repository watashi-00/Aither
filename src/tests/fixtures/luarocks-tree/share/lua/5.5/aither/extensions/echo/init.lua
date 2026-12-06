return {
    initialize = function(_, config)
        local prefix = config.prefix or ""
        return {
            echo = function(arguments)
                return { message = prefix .. arguments.message }
            end
        }
    end
}
