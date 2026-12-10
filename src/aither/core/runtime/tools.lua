local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")

--- Tool registration and allowlisting for the Runtime.
local Tools = {}

function Tools.register_host(self)
    local configured = self.config.tools and self.config.tools.host or {}
    local allowed_names = self.config.tools and self.config.tools.allow or {}
    local allowed_by_name = {}
    for _, name in ipairs(allowed_names) do
        allowed_by_name[name] = true
    end

    for _, descriptor in ipairs(configured) do
        self.tool_registry:register(descriptor.name, {
            name = descriptor.name,
            description = descriptor.description,
            input_schema = descriptor.input_schema,
            timeout = descriptor.timeout_ms or 30000,
            permissions = {},
            allowed = allowed_by_name[descriptor.name] == true,
            host = true
        })
    end
end

function Tools.register(self, tool)
    if self.state ~= "CREATED" then
        error("registry_frozen: tool registry is frozen", 3)
    end
    if type(tool) ~= "table" then
        error("registry_invalid_entry: tool must be a table", 3)
    end
    if type(tool.name) ~= "string" then
        error("registry_invalid_entry: tool name must be a string", 3)
    end
    if type(tool.handler) ~= "function" then
        error("registry_invalid_entry: tool '" .. tool.name .. "' requires a handler function", 3)
    end
    if type(tool.input_schema) ~= "table"
        or tool.input_schema.type ~= "object" then
        error("registry_invalid_entry: tool '" .. tool.name .. "' input_schema must have type = 'object'", 3)
    end
    local schema_valid, schema_error = Schema.validate(tool.input_schema)
    if not schema_valid then
        error(
            "registry_invalid_entry: tool '" .. tool.name .. "' input_schema: "
                .. schema_error,
            3
        )
    end
    if tool.timeout ~= nil
        and not Validation.is_finite_positive_number(tool.timeout) then
        error("registry_invalid_entry: tool '" .. tool.name .. "' timeout must be positive", 3)
    end
    if tool.timeout == nil then
        tool.timeout = 30000
    end
    if tool.permissions ~= nil then
        if type(tool.permissions) ~= "table" then
            error("registry_invalid_entry: tool '" .. tool.name .. "' permissions must be a list", 3)
        end
        for index, permission in ipairs(tool.permissions) do
            if not Validation.is_non_empty_string(permission) then
                error("registry_invalid_entry: tool '" .. tool.name .. "' permissions[" .. tostring(index) .. "] must be a non-empty string", 3)
            end
        end
        if rawlen(tool.permissions) ~= #tool.permissions then
            error("registry_invalid_entry: tool '" .. tool.name .. "' permissions must be a dense array", 3)
        end
    else
        tool.permissions = {}
    end
    local allowed = self.config.tools and self.config.tools.allow
    if type(allowed) == "table" then
        tool.allowed = false
        for _, name in ipairs(allowed) do
            if name == tool.name then
                tool.allowed = true
                break
            end
        end
    else
        tool.allowed = false
    end
    return self.tool_registry:register(tool.name, tool)
end

function Tools.list_allowed(self)
    local names = self.tool_registry:list()
    local allowed = {}
    for _, name in ipairs(names) do
        local tool = self.tool_registry:get(name)
        if tool.allowed then
            allowed[#allowed + 1] = name
        end
    end
    return allowed
end

return Tools
