local PolicyTestProvider = {}

function PolicyTestProvider.new(options)
    return {
        supports_tools = true,
        chat = function(_, messages, options)
            local provider_name = options and options.provider_name or "unknown"
            return {
                model = provider_name,
                message = {
                    role = "assistant",
                    content = "reply from " .. provider_name
                }
            }
        end
    }
end

return PolicyTestProvider
