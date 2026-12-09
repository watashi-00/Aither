local AsyncToolProvider = {}

function AsyncToolProvider.new(options)
    return {
        supports_tools = true,
        chat = function(_, messages)
            return {
                model = options.model or "async-tool-model",
                message = {
                    role = "assistant",
                    content = "async tool provider response"
                }
            }
        end,
        chat_stream = function(_, messages, options)
            local returned = false
            return {
                next = function()
                    if returned then
                        return nil
                    end
                    returned = true
                    return {
                        type = "completed",
                        response = {
                            model = options.model or "async-tool-model",
                            message = {
                                role = "assistant",
                                content = "async tool provider stream response"
                            }
                        }
                    }
                end,
                close = function() end
            }
        end,
        supports_worker_transport = false
    }
end

return AsyncToolProvider
