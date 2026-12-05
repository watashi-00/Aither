---@class AitherTransportChannel
---@field send fun(self: AitherTransportChannel, bytes: string, timeout_ms: integer|nil)
---@field receive fun(self: AitherTransportChannel, capacity: integer|nil, timeout_ms: integer|nil): string|nil
---@field close fun(self: AitherTransportChannel)

---@class AitherTransport
---@field supports_cancellation? boolean
---@field monotonic_ms fun(): integer
---@field open_tcp fun(host: string, port: integer, timeout_ms: integer|nil, total_timeout_ms: integer|nil, cancel_token: string|nil): AitherTransportChannel
---@field open_tls? fun(host: string, port: integer, timeout_ms: integer|nil, total_timeout_ms: integer|nil, cancel_token: string|nil): AitherTransportChannel

---@type AitherTransport
local NativeTransport = require("aither.transport._native")

return NativeTransport
