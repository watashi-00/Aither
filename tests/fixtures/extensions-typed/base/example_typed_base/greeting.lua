local Greeting = {}

function Greeting.greet(arguments)
    local suffix = arguments.excited and "!" or "."
    return {
        greeting = "Hello, " .. arguments.name .. suffix,
        tags = { "typed", "multi-module" }
    }
end

return Greeting
