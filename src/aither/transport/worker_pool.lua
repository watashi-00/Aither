local WorkerTransport = {}
local Validation = require("aither.utils.validation")

local DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024

local function new_channel(
    pool,
    execution,
    host,
    port,
    timeout_ms,
    total_timeout_ms,
    max_response_bytes,
    use_tls
)
    local channel = {
        pool = pool,
        execution = execution,
        deadline_ms = execution.deadline_ms,
        host = host,
        port = port,
        use_tls = use_tls,
        timeout_ms = timeout_ms,
        total_timeout_ms = total_timeout_ms,
        max_response_bytes = max_response_bytes or DEFAULT_MAX_RESPONSE_BYTES,
        buffer = "",
        offset = 1,
        terminal = false,
        terminal_type = nil,
        terminal_error = nil,
        closed = false,
        native_id = nil
    }

    function channel:send(request)
        if self.closed then
            error("Asynchronous transport channel is closed", 2)
        end
        if self.native_id ~= nil then
            error("Asynchronous transport channel already submitted a request", 2)
        end

        local total_timeout_ms = self.total_timeout_ms
        if self.deadline_ms ~= nil then
            local remaining_ms = self.deadline_ms
                - require("aither.transport.native").monotonic_ms()
            if remaining_ms <= 0 then
                error("Runtime execution deadline expired before transport submission", 2)
            end
            total_timeout_ms = math.min(total_timeout_ms, remaining_ms)
        end
        local id, error_code = self.pool:submit(
            self.host,
            self.port,
            request,
            self.timeout_ms,
            total_timeout_ms,
            self.max_response_bytes,
            self.use_tls
        )
        if not id then
            error("Could not submit transport request: " .. tostring(error_code), 2)
        end
        self.native_id = id
        self.execution.native_id = id
        self.execution.channel = self
    end

    function channel:receive(capacity)
        if not Validation.is_positive_integer(capacity) then
            error("Asynchronous transport receive capacity must be positive", 2)
        end
        while self.offset > #self.buffer and not self.terminal do
            if not coroutine.isyieldable() then
                error("Asynchronous transport reads require a yieldable coroutine", 2)
            end
            coroutine.yield("io")
        end

        if self.offset <= #self.buffer then
            local last = math.min(#self.buffer, self.offset + capacity - 1)
            local chunk = self.buffer:sub(self.offset, last)
            self.offset = last + 1
            if self.offset > #self.buffer then
                self.buffer = ""
                self.offset = 1
            end
            return chunk
        end
        if self.terminal_type == "failed" then
            error("Asynchronous transport failed: " .. tostring(self.terminal_error), 2)
        end
        if self.terminal_type == "cancelled" then
            error("Asynchronous transport was cancelled", 2)
        end
        return nil
    end

    function channel:push(bytes)
        if self.closed or #bytes == 0 then
            return
        end
        if self.offset > 1 then
            self.buffer = self.buffer:sub(self.offset) .. bytes
            self.offset = 1
        else
            self.buffer = self.buffer .. bytes
        end
    end

    function channel:finish(event_type, error_message)
        self.terminal = true
        self.terminal_type = event_type
        self.terminal_error = error_message
    end

    function channel:close()
        if self.closed then
            return
        end
        self.closed = true
        if self.native_id ~= nil and not self.terminal then
            self.pool:cancel(self.native_id)
        end
    end

    return channel
end

---@param pool AitherNativeWorkerPool
---@param execution table
---@return AitherTransport
function WorkerTransport.new(pool, execution)
    return {
        supports_cancellation = true,
        -- Backoff sleeps on this transport yield the execution
        -- coroutine in slices instead of blocking the owner thread, so
        -- the scheduler or service loop can process the cancellation
        -- or disconnect the sleep is waiting to observe.
        yields_on_sleep = true,
        monotonic_ms = function()
            return require("aither.transport.native").monotonic_ms()
        end,
        -- Cancellation predicate for the synchronous stretches between
        -- worker stages (VectorStore calls, batch boundaries), where no
        -- channel operation is in flight for the pool to interrupt. For
        -- standalone service tasks it also probes the client socket
        -- without blocking, so a disconnect during a synchronous stage
        -- is observed at the next boundary instead of after the next
        -- provider request starts; a half-close counts as a disconnect,
        -- matching the service connection-close contract, and extra
        -- bytes from a still-connected client are discarded.
        is_cancelled = function()
            if execution.cancel_requested == true
                or execution.client_disconnected == true then
                return true
            end
            local inbound = execution.inbound_channel
            if inbound and type(inbound.try_receive) == "function" then
                local ok, chunk, status = pcall(
                    inbound.try_receive, inbound, 8192)
                if not ok or (chunk == nil and status ~= "pending") then
                    execution.client_disconnected = true
                    if execution.channel then
                        pcall(function()
                            execution.channel:close()
                        end)
                    end
                    return true
                end
            end
            return false
        end,
        open_tcp = function(
            host,
            port,
            timeout_ms,
            total_timeout_ms,
            cancel_token,
            max_response_bytes
        )
            if cancel_token ~= nil then
                error("Worker transport manages cancellation through the Runtime", 2)
            end
            return new_channel(
                pool,
                execution,
                host,
                port,
                timeout_ms,
                total_timeout_ms,
                max_response_bytes,
                false
            )
        end,
        open_tls = function(
            host,
            port,
            timeout_ms,
            total_timeout_ms,
            cancel_token,
            max_response_bytes
        )
            if cancel_token ~= nil then
                error("Worker transport manages cancellation through the Runtime", 2)
            end
            return new_channel(
                pool,
                execution,
                host,
                port,
                timeout_ms,
                total_timeout_ms,
                max_response_bytes,
                true
            )
        end
    }
end

return WorkerTransport
