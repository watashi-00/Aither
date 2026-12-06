return {
    initialize = function()
        return {
            echo = function(arguments)
                return { message = "local:" .. arguments.message }
            end
        }
    end
}
