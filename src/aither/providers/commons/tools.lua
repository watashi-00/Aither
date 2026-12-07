local JSON = require("aither.codecs.json")

local Tools = {}

function Tools.normalize_function_definitions(tools, provider_name)
    if tools == nil then
        return nil
    end
    if type(tools) ~= "table" then
        error(provider_name .. " chat tools must be an array", 3)
    end

    local result = {}
    for index, tool in ipairs(tools) do
        local definition = type(tool) == "table" and tool["function"] or nil
        if type(definition) ~= "table"
            or type(definition.name) ~= "string"
            or type(definition.parameters) ~= "table" then
            error(provider_name .. " chat received an invalid function tool", 3)
        end
        result[index] = {
            name = definition.name,
            description = definition.description or "",
            parameters = definition.parameters
        }
    end
    return result
end

function Tools.validate_call(call, provider_name)
    if type(call) ~= "table"
        or type(call.id) ~= "string"
        or call.id == ""
        or type(call.name) ~= "string"
        or call.name == ""
        or type(call.arguments) ~= "table" then
        error(provider_name .. " assistant messages contain an invalid tool call", 3)
    end
end

function Tools.output(content, provider_name, message_kind)
    if type(content) == "table" then
        return JSON.encode(content)
    end
    if type(content) ~= "string" then
        error(provider_name .. " " .. message_kind
            .. " require string or JSON content", 3)
    end
    return content
end

return Tools
