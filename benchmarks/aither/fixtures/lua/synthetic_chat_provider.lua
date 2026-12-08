--[[
Deterministic synthetic chat provider for the resident Aitheron capacity benchmark.

It returns a response containing the last user message content, prefixed with a
monotonically increasing turn counter. The provider is intentionally stateless
with respect to Aitheron identity: all state isolation is verified by the
benchmark script inspecting each Aitheron's retained history.
]]
local Synthetic = {}
Synthetic.__index = Synthetic

function Synthetic.new(options)
    return setmetatable({
        model = options and options.model or "synthetic-benchmark-model",
        turn_counter = 0,
    }, Synthetic)
end

function Synthetic:chat(messages, options)
    if type(messages) ~= "table" then
        error("synthetic provider: messages must be a table", 2)
    end
    self.turn_counter = self.turn_counter + 1
    local last_user = ""
    for index = #messages, 1, -1 do
        if messages[index].role == "user" then
            last_user = messages[index].content
            break
        end
    end
    return {
        message = {
            role = "assistant",
            content = string.format("synthetic-turn-%d:%s", self.turn_counter, last_user)
        },
        model = self.model
    }
end

return Synthetic
