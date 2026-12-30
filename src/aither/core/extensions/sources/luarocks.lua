local FileSystem = require("aither.fs")

local LuaRocksSource = {}
local Validation = require("aither.utils.validation")
LuaRocksSource.__index = LuaRocksSource

local function join_path(directory, path)
    if directory:sub(-1) == "/" or directory:sub(-1) == "\\" then
        return directory .. path
    end
    return directory .. "/" .. path
end

local function validate_module_name(name)
    if type(name) ~= "string" or name == "" then
        return false
    end
    if name:sub(1, 1) == "." or name:sub(-1) == "." or name:find("..", 1, true) then
        return false
    end
    for segment in name:gmatch("[^%.]+") do
        if not segment:match("^[%a_][%w_]*$") then
            return false
        end
    end
    return true
end

---@class AitherLuarocksSource: AitherExtensionSource
---@field tree string
---@field namespace string
---@field lua_version string
---@field share_path string
---@field lib_path string
---@field configure fun(self: AitherLuarocksSource)

---@param tree string
---@param namespace string
---@return AitherLuarocksSource
function LuaRocksSource.new(tree, namespace)
    if not Validation.is_non_empty_string(tree) then
        error("LuaRocks tree path must be a non-empty string", 2)
    end
    if tree:find("?", 1, true) or tree:find(";", 1, true) then
        error("LuaRocks tree path must not contain '?' or ';'", 2)
    end
    if not validate_module_name(namespace) then
        error("LuaRocks extension namespace must be a dotted Lua module name", 2)
    end

    local lua_version = _VERSION:match("^Lua (%d+%.%d+)$")
    if not lua_version then
        error("Could not determine the Lua version for the LuaRocks tree", 2)
    end

    local share_path = join_path(tree, "share/lua/" .. lua_version)
    local lib_path = join_path(tree, "lib/lua/" .. lua_version)
    return setmetatable({
        tree = tree,
        namespace = namespace,
        lua_version = lua_version,
        share_path = share_path,
        lib_path = lib_path
    }, LuaRocksSource)
end

-- Computes the tree search path prefixes without applying them.
-- The loader prepends them only while extension code from this
-- source runs, so configuring a source never leaves the tree on
-- package.path or package.cpath after loading.
function LuaRocksSource:configure()
    local namespace_path = self.namespace:gsub("%.", "/")
    local extension_root = join_path(self.share_path, namespace_path)
    local normalized_share = self.share_path:gsub("\\", "/")
    local normalized_lib = self.lib_path:gsub("\\", "/")
    local share_prefix = normalized_share .. "/?.lua;"
        .. normalized_share .. "/?/init.lua;"
    local c_module_suffix = package.cpath:match("%?([^;]+)")
    if not c_module_suffix then
        error("Could not determine the Lua C module extension from package.cpath", 2)
    end
    local c_path_prefix = normalized_lib .. "/?" .. c_module_suffix .. ";"
    self.extension_root = extension_root
    self.package_path_prefix = share_prefix
    self.package_cpath_prefix = c_path_prefix
    return {
        path = share_prefix,
        cpath = c_path_prefix
    }
end

---@return table[]
function LuaRocksSource:discover()
    if not self.extension_root then
        error("LuaRocks source must be configured before discovery", 2)
    end
    local manifests = FileSystem.list_extension_manifests(
        self.extension_root,
        false
    )
    local discovered = {}
    for _, manifest_path in ipairs(manifests) do
        local normalized_path = manifest_path:gsub("\\", "/")
        local directory = normalized_path:match("^(.*)/manifest%.lua$")
        local module_segment = directory and directory:match("([^/]+)$")
        if not validate_module_name(module_segment) or module_segment:find("%.") then
            error(
                "LuaRocks extension directory must be a valid Lua module name: "
                    .. tostring(module_segment),
                2
            )
        end
        discovered[#discovered + 1] = {
            manifest_path = manifest_path,
            module_name = self.namespace .. "." .. module_segment
        }
    end
    return discovered
end

return LuaRocksSource
