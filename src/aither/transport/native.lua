---@class AitherTransportChannel
---@field send fun(self: AitherTransportChannel, bytes: string, timeout_ms: integer|nil)
---@field receive fun(self: AitherTransportChannel, capacity: integer|nil, timeout_ms: integer|nil): string|nil
---@field try_receive fun(self: AitherTransportChannel, capacity: integer|nil): string|nil, "pending"|nil
---@field start_tls fun(self: AitherTransportChannel, host: string, verify: boolean, ca_file: string|nil, timeout_ms: integer|nil): boolean
---@field tls_channel_binding fun(self: AitherTransportChannel): string|nil
---@field close fun(self: AitherTransportChannel)

---@class AitherTransportListener
---@field accept fun(self: AitherTransportListener, wait_timeout_ms: integer|nil, channel_timeout_ms: integer|nil): AitherTransportChannel|nil
---@field port fun(self: AitherTransportListener): integer
---@field close fun(self: AitherTransportListener)

---@class AitherNativeWorkerPool
---@field submit fun(self: AitherNativeWorkerPool, host: string, port: integer, request: string, timeout_ms: integer, total_timeout_ms: integer, max_response_bytes: integer, use_tls: boolean|nil): integer?, string?
---@field cancel fun(self: AitherNativeWorkerPool, id: integer): boolean, string?
---@field poll fun(self: AitherNativeWorkerPool, event_limit: integer?): AitherNativeTransportEvent[]
---@field wait fun(self: AitherNativeWorkerPool, timeout_ms: integer): boolean
---@field stats fun(self: AitherNativeWorkerPool): AitherWorkerPoolStats
---@field close fun(self: AitherNativeWorkerPool)

---@class AitherQueueWaitStats
---@field average number
---@field maximum number
---@field samples integer

---@class AitherWorkerPoolStats
---@field workers_busy integer
---@field pool_queued integer
---@field queue_wait_ms AitherQueueWaitStats

---@class AitherNativeTransportEvent
---@field id integer
---@field type "data"|"completed"|"failed"|"cancelled"
---@field data string?
---@field error string?

---@class AitherTransport
---@field supports_cancellation? boolean
---@field monotonic_ms fun(): integer
---@field open_tcp fun(host: string, port: integer, timeout_ms: integer|nil, total_timeout_ms: integer|nil, cancel_token_id: integer|nil, max_response_bytes: integer|nil): AitherTransportChannel
---@field listen_tcp fun(host: string, port: integer, backlog: integer|nil): AitherTransportListener
---@field open_tls? fun(host: string, port: integer, timeout_ms: integer|nil, total_timeout_ms: integer|nil, cancel_token_id: integer|nil): AitherTransportChannel
---@field register_cancel_token fun(token_id: integer, token: userdata)
---@field unregister_cancel_token fun(token_id: integer)
---@field cancel_token_cancelled fun(token_id: integer): boolean
---@field new_worker_pool fun(worker_count: integer, max_tasks: integer, max_pending_events: integer): AitherNativeWorkerPool
---@field install_shutdown_handlers fun(): boolean
---@field shutdown_requested fun(): boolean
---@field sha256 fun(data: string): string
---@field md5 fun(data: string): string
---@field hmac_sha256 fun(key: string, data: string): string
---@field pbkdf2_sha256 fun(password: string, salt: string, iterations: integer, key_length: integer): string
---@field random_bytes fun(count: integer): string

---@type AitherTransport
local NativeTransport = require("aither.transport._native")

return NativeTransport
