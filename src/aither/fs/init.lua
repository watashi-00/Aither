---@class AitherFileSystem
---@field list_extension_manifests fun(root: string, allow_missing: boolean): string[]

---@type AitherFileSystem
local FileSystem = require("aither.fs._native")

return FileSystem
