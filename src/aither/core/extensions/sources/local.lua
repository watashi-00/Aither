local FileSystem = require("aither.fs")

---@class AitherExtensionSource
---@field discover fun(self: AitherExtensionSource): table[]

---@class AitherLocalExtensionSource: AitherExtensionSource
---@field path string
---@field allow_missing boolean
local LocalSource = {}
local Validation = require("aither.utils.validation")
LocalSource.__index = LocalSource

---@param path string
---@param allow_missing boolean
---@return AitherLocalExtensionSource
function LocalSource.new(path, allow_missing)
    if not Validation.is_non_empty_string(path) then
        error("Local extension source path must be a non-empty string", 2)
    end
    if type(allow_missing) ~= "boolean" then
        error("Local extension source allow_missing must be a boolean", 2)
    end
    return setmetatable({
        path = path,
        allow_missing = allow_missing
    }, LocalSource)
end

---@return table[]
function LocalSource:discover()
    local manifests = FileSystem.list_extension_manifests(
        self.path,
        self.allow_missing
    )
    local discovered = {}
    for _, manifest_path in ipairs(manifests) do
        discovered[#discovered + 1] = {
            manifest_path = manifest_path
        }
    end
    return discovered
end

return LocalSource
