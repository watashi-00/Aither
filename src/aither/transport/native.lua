---@class AitherTransportChannel
---@field send fun(self: AitherTransportChannel, bytes: string)
---@field receive fun(self: AitherTransportChannel, capacity: integer|nil, timeout_ms: integer|nil): string|nil
---@field close fun(self: AitherTransportChannel)

---@class AitherTransport
---@field open_tcp fun(host: string, port: integer, timeout_ms: integer|nil): AitherTransportChannel
---@field open_tls? fun(host: string, port: integer, timeout_ms: integer|nil): AitherTransportChannel

---@type AitherTransport
local NativeTransport = require("aither.transport._native")

return NativeTransport
