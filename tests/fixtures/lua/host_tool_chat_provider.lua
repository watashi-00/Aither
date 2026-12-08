local HostToolChatProvider = {}

local function stream(response)
    local returned = false
    return {
        next = function()
            if returned then
                return nil
            end
            returned = true
            return { type = "completed", response = response }
        end,
        close = function() end
    }
end

function HostToolChatProvider.new(options)
    return {
        supports_tools = true,
        chat = function()
            error("Host-owned tool test provider must use chat_stream")
        end,
        chat_stream = function(_, messages)
            local last = messages[#messages]
            if last.role == "user" then
                return stream({
                    model = options.model,
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            {
                                id = "host-call-" .. last.content,
                                name = "lookup_host_value",
                                arguments = { request = last.content }
                            }
                        }
                    }
                })
            end

            return stream({
                model = options.model,
                finish_reason = "stop",
                message = {
                    role = "assistant",
                    content = "model received: " .. tostring(last.content)
                }
            })
        end
    }
end

return HostToolChatProvider
