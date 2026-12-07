local ResourceLimitChatProvider = {}

function ResourceLimitChatProvider.new()
    return {
        chat = function(_, messages)
            local prompt = messages[#messages].content
            if prompt == "memory" then
                local allocations = {}
                while true do
                    allocations[#allocations + 1] = string.rep("x", 1024)
                end
            elseif prompt == "instructions" then
                while true do
                end
            elseif prompt == "coroutine" then
                local thread = coroutine.create(function()
                    while true do
                    end
                end)
                assert(coroutine.resume(thread))
            elseif prompt == "coroutine_wrap" then
                coroutine.wrap(function()
                    while true do
                    end
                end)()
            elseif prompt == "debug_hook" then
                assert(not pcall(debug.sethook))
                while true do
                end
            end

            return {
                message = {
                    role = "assistant",
                    content = "healthy"
                },
                model = "resource-limit-test"
            }
        end
    }
end

return ResourceLimitChatProvider
