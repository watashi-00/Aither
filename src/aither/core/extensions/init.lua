local Extensions = {}
local ExtensionManager = {}
ExtensionManager.__index = ExtensionManager

local API_VERSION = 1

local function non_empty_string(value)
    return type(value) == "string" and not value:match("^%s*$")
end

local function join_path(directory, path)
    if directory:sub(-1) == "/" or directory:sub(-1) == "\\" then
        return directory .. path
    end
    return directory .. "/" .. path
end

local function load_lua_file(path, description)
    local chunk, load_error = loadfile(path)
    if not chunk then
        error("Could not load " .. description .. ": " .. tostring(load_error), 0)
    end

    local ok, value = pcall(chunk)
    if not ok then
        error("Error while loading " .. description .. ": " .. tostring(value), 0)
    end
    return value
end

local function validate_entrypoint(entrypoint)
    if not non_empty_string(entrypoint) then
        error("Extension manifest requires a non-empty entrypoint", 3)
    end

    local normalized = entrypoint:gsub("\\", "/")
    if normalized:sub(1, 1) == "/"
        or normalized:match("^[%a]:")
        or normalized:sub(-4) ~= ".lua" then
        error("Extension entrypoint must be a relative Lua file path", 3)
    end
    for segment in normalized:gmatch("[^/]+") do
        if segment == "." or segment == ".." then
            error("Extension entrypoint must not contain dot path segments", 3)
        end
    end
    return normalized
end

local function validate_manifest(manifest)
    if type(manifest) ~= "table" then
        error("Extension manifest must return a table", 3)
    end
    if not non_empty_string(manifest.name)
        or not manifest.name:match("^[%a][%w%._%-]*$") then
        error("Extension manifest name must be a valid extension identifier", 3)
    end
    if not non_empty_string(manifest.version) then
        error("Extension manifest requires a version", 3)
    end
    if type(manifest.aither_api) ~= "number"
        or manifest.aither_api % 1 ~= 0
        or manifest.aither_api ~= API_VERSION then
        error("Extension requires an unsupported Aither extension API version", 3)
    end
    return validate_entrypoint(manifest.entrypoint)
end

local function extend_package_path(extension_path)
    local normalized = extension_path:gsub("\\", "/")
    if normalized:find("?", 1, true) or normalized:find(";", 1, true) then
        error("Extension path must not contain '?' or ';'", 3)
    end
    if normalized:sub(-1) ~= "/" then
        normalized = normalized .. "/"
    end

    local prefix = normalized .. "?.lua;" .. normalized .. "?/init.lua;"
    if not package.path:find(prefix, 1, true) then
        package.path = prefix .. package.path
    end
end

local function extension_directory(manifest_path)
    local normalized = manifest_path:gsub("\\", "/")
    if normalized:match("[^/]+$") ~= "manifest.lua" then
        error("Extension path must point to a manifest.lua file", 3)
    end

    local directory = normalized:match("^(.*)/[^/]+$") or "."
    if directory == "" and normalized:sub(1, 1) == "/" then
        return "/"
    end
    return directory
end

---@class AitherExtensionManager
---@field runtime AitherRuntime
---@field extensions table<string, AitherLoadedExtension>
---@field order string[]
---@field load fun(self: AitherExtensionManager, manifest_path: string, config: table?): table
---@field load_all fun(self: AitherExtensionManager, root_path: string?): table[]
---@field invoke fun(self: AitherExtensionManager, name: string, method: string, arguments: table?): any
---@field shutdown_all fun(self: AitherExtensionManager): string?

---@class AitherLoadedExtension
---@field manifest table
---@field definition table
---@field instance table

---@param runtime AitherRuntime
---@return AitherExtensionManager
function Extensions.new(runtime)
    return setmetatable({
        runtime = runtime,
        extensions = {},
        order = {}
    }, ExtensionManager)
end

---@param manifest_path string
---@param config table?
---@return table
function ExtensionManager:load(manifest_path, config)
    if not non_empty_string(manifest_path) then
        error("Extension manifest path must be a non-empty string", 2)
    end
    if config ~= nil and type(config) ~= "table" then
        error("Extension configuration must be a table", 2)
    end

    local directory = extension_directory(manifest_path)
    local previous_package_path = package.path
    local ok, result = pcall(function()
        extend_package_path(directory)

        local manifest = load_lua_file(
            manifest_path,
            "extension manifest"
        )
        local entrypoint = validate_manifest(manifest)
        if self.extensions[manifest.name] then
            error("Extension is already loaded: " .. manifest.name, 0)
        end

        local definition = load_lua_file(
            join_path(directory, entrypoint),
            "extension entrypoint"
        )
        if type(definition) ~= "table" or type(definition.initialize) ~= "function" then
            error("Extension entrypoint must return a table with initialize(runtime, config)", 0)
        end
        if definition.shutdown ~= nil and type(definition.shutdown) ~= "function" then
            error("Extension shutdown must be a function when provided", 0)
        end

        local initialized, instance = pcall(
            definition.initialize,
            self.runtime,
            config or {}
        )
        if not initialized then
            error(
                "Extension initialization failed for " .. manifest.name .. ": "
                    .. tostring(instance),
                0
            )
        end
        if type(instance) ~= "table" then
            error("Extension initialize must return a table of operations", 0)
        end
        for method, operation in pairs(instance) do
            if type(method) ~= "string" or type(operation) ~= "function" then
                error("Extension operations must be named functions", 0)
            end
        end

        self.extensions[manifest.name] = {
            manifest = manifest,
            definition = definition,
            instance = instance
        }
        self.order[#self.order + 1] = manifest.name
        return {
            name = manifest.name,
            version = manifest.version,
            state = "ACTIVE"
        }
    end)

    if not ok then
        package.path = previous_package_path
        error(result, 2)
    end
    return result
end

---@param root_path string?
---@return table[]
function ExtensionManager:load_all(root_path)
    local use_default_root = root_path == nil
    local root = use_default_root and "extensions" or root_path
    if not non_empty_string(root) then
        error("Extension root path must be a non-empty string", 2)
    end

    local FileSystem = require("aither.fs")
    local manifests = FileSystem.list_extension_manifests(root, use_default_root)
    local loaded = {}
    for _, manifest_path in ipairs(manifests) do
        loaded[#loaded + 1] = self:load(manifest_path)
    end
    return setmetatable(loaded, { __aither_array = true })
end

---@param name string
---@param method string
---@param arguments table?
---@return any
function ExtensionManager:invoke(name, method, arguments)
    if not non_empty_string(name) then
        error("Extension name must be a non-empty string", 2)
    end
    if not non_empty_string(method) then
        error("Extension operation must be a non-empty string", 2)
    end
    if arguments ~= nil and type(arguments) ~= "table" then
        error("Extension arguments must be a table", 2)
    end

    local loaded = self.extensions[name]
    if not loaded then
        error("Extension is not loaded: " .. name, 2)
    end
    local operation = loaded.instance[method]
    if type(operation) ~= "function" then
        error("Extension operation is not available: " .. name .. "." .. method, 2)
    end

    local ok, result = pcall(operation, arguments or {})
    if not ok then
        error(
            "Extension call failed for " .. name .. "." .. method .. ": " .. tostring(result),
            2
        )
    end
    return result
end

---@return string?
function ExtensionManager:shutdown_all()
    local errors = {}
    for index = #self.order, 1, -1 do
        local name = self.order[index]
        local loaded = self.extensions[name]
        if loaded.definition.shutdown then
            local ok, err = pcall(
                loaded.definition.shutdown,
                loaded.instance,
                self.runtime
            )
            if not ok then
                errors[#errors + 1] = name .. ": " .. tostring(err)
            end
        end
    end

    self.extensions = {}
    self.order = {}
    if #errors > 0 then
        return "Extension shutdown failed: " .. table.concat(errors, "; ")
    end
end

Extensions.API_VERSION = API_VERSION

return Extensions
