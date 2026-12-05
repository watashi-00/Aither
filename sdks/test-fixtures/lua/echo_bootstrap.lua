require("aither.transport.native")

local Aither = require("aither")

---@class AitherEchoRuntime : AitherRuntime
---@field echo fun(self: AitherEchoRuntime, value: any): any

return function(config)
    if type(config.model) ~= "string" or config.model == "" then
        error("Echo bootstrap requires a host-selected model name", 2)
    end

    local runtime = Aither.new({
        max_agents = 1,
        debug = false,
        timeout = 5,
        chat_provider = {
            chat = function(_, messages)
                return {
                    message = {
                        role = "assistant",
                        content = messages[#messages].content
                    },
                    model = config.model,
                    finish_reason = "stop",
                    usage = {
                        prompt_tokens = 1,
                        completion_tokens = 2,
                        total_tokens = 3
                    }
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
