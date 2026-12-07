local CustomChatProvider = {}

function CustomChatProvider.new(options)
    return {
        chat = function(_, messages)
            return {
                message = {
                    role = "assistant",
                    content = "custom:" .. messages[#messages].content
                },
                model = options.model
            }
        end,
        embed = function(_, input)
            return {
                vector = { #input },
                model = options.model
            }
        end
    }
end

return CustomChatProvider
