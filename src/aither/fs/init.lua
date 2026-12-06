---@class AitherFileSystem
---@field list_extension_manifests fun(root: string, allow_missing: boolean): string[]
---@field acquire_lock fun(path: string): table?, string? The returned lock must be closed to release it.
---@field read_file fun(path: string, maximum_size: integer): string?, string?
---@field write_atomic fun(path: string, contents: string): boolean?, string?

---@type AitherFileSystem
local FileSystem = require("aither.fs._native")

return FileSystem
