require("aither.transport.native")

local Aither = require("aither")

---@class AitherEchoRuntime : AitherRuntime
---@field echo fun(self: AitherEchoRuntime, value: any): any

return function(config)
    if type(config.model) ~= "string" or config.model == "" then
        error("Echo bootstrap requires a host-selected model name", 2)
    end

    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 1,
        max_aitheron_history_turns = config.max_aitheron_history_turns,
        debug = false,
        timeout = 5,
        chat_provider = {
            chat = function(_, messages)
                if messages[1].role ~= "system"
                    or messages[1].content ~= config.expected_instructions then
                    error("Agent instructions were not included in the chat context", 2)
                end

                local user_turns = 0
                for _, message in ipairs(messages) do
                    if message.role == "user" then
                        user_turns = user_turns + 1
                    end
                end
                return {
                    message = {
                        role = "assistant",
                        content = user_turns .. ":" .. messages[#messages].content
                    },
                    model = config.model,
                    finish_reason = "stop",
                    usage = {
                        prompt_tokens = 1,
                        completion_tokens = 2,
                        total_tokens = 3
                    }
                }
            end,
            chat_stream = function(_, messages)
                if messages[1].role ~= "system"
                    or messages[1].content ~= config.expected_instructions then
                    error("Agent instructions were not included in the chat context", 2)
                end

                local user_turns = 0
                for _, message in ipairs(messages) do
                    if message.role == "user" then
                        user_turns = user_turns + 1
                    end
                end
                local content = user_turns .. ":" .. messages[#messages].content
                local events = {
                    { type = "delta", content = content:sub(1, 2) },
                    { type = "delta", content = content:sub(3) },
                    {
                        type = "completed",
                        response = {
                            message = { role = "assistant", content = content },
                            model = config.model,
                            finish_reason = "stop",
                            usage = {
                                prompt_tokens = 1,
                                completion_tokens = 2,
                                total_tokens = 3
                            }
                        }
                    }
                }
                local position = 0
                return {
                    next = function()
                        position = position + 1
                        return events[position]
                    end,
                    close = function() end
                }
            end
        },
        embedding_provider = {
            embed = function(_, text)
                return {
                    vector = { #text, 0.5 },
                    model = config.model
                }
            end
        }
    })
    ---@cast runtime AitherEchoRuntime
    function runtime:echo(value)
        return value
    end
    return runtime
end
