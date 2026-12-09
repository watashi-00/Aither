local Validation = require("aither.utils.validation")

local AsyncTools = {}
local AsyncTools_mt = {}
AsyncTools_mt.__index = AsyncTools

local ASYNC_TOOL_KIND = "async_tool"
local ASYNC_STORAGE_KIND = "async_storage"

local function monotonic_ms(runtime)
    if runtime.scheduler then
        return runtime.scheduler.clock()
    end
    if runtime.transport_monotonic_ms then
        return runtime.transport_monotonic_ms()
    end
    return require("aither.transport.native").monotonic_ms()
end

local function validate_tool_request(request)
    if type(request) ~= "table" then
        error("async tool request must be a table", 3)
    end
    if type(request.name) ~= "string" or request.name == "" then
        error("async tool request name must be a non-empty string", 3)
    end
    if request.arguments ~= nil and type(request.arguments) ~= "table" then
        error("async tool request arguments must be a table", 3)
    end
    local timeout_ms = request.timeout_ms
    if timeout_ms == nil then
        timeout_ms = 30000
    end
    if not Validation.is_positive_integer(timeout_ms) then
        error("async tool request timeout_ms must be a positive integer", 3)
    end
    return timeout_ms
end

local function validate_storage_request(request)
    if type(request) ~= "table" then
        error("async storage request must be a table", 3)
    end
    if type(request.capability) ~= "string" or request.capability == "" then
        error("async storage request capability must be a non-empty string", 3)
    end
    if request.capability ~= "session_store" and request.capability ~= "vector_store" then
        error("async storage request capability must be 'session_store' or 'vector_store'", 3)
    end
    if type(request.operation) ~= "string" or request.operation == "" then
        error("async storage request operation must be a non-empty string", 3)
    end
    if request.arguments ~= nil and type(request.arguments) ~= "table" then
        error("async storage request arguments must be a table", 3)
    end
    local timeout_ms = request.timeout_ms
    if timeout_ms == nil then
        timeout_ms = 30000
    end
    if not Validation.is_positive_integer(timeout_ms) then
        error("async storage request timeout_ms must be a positive integer", 3)
    end
    return timeout_ms
end

---@param runtime AitherRuntime
---@return AsyncTools
function AsyncTools.new(runtime)
    local self = setmetatable({}, AsyncTools_mt)
    self.runtime = runtime
    self.pending = {}
    self.next_id = 0
    self.completed_events = {}
    self.cancellation_events = {}
    return self
end

---@param request table { name, arguments?, timeout_ms? }
---@return integer execution_id
---@return string? error_code
function AsyncTools:submit_tool(request)
    local runtime = self.runtime
    if runtime.state ~= "RUNNING" then
        error("Runtime must be RUNNING to submit async tools", 2)
    end
    if not runtime.scheduler then
        error("Runtime concurrency is not configured", 2)
    end

    local timeout_ms = validate_tool_request(request)
    local started = monotonic_ms(runtime)
    local deadline_ms = started + timeout_ms

    local scheduler_request = {
        runtime_kind = ASYNC_TOOL_KIND,
        name = request.name,
        arguments = request.arguments or {},
        tool_name = request.name,
        timeout_ms = timeout_ms
    }

    local id, err = runtime.scheduler:submit(
        scheduler_request,
        "host_tool",
        deadline_ms,
        nil
    )
    if not id then
        return nil, err
    end

    self.next_id = self.next_id + 1
    local async_id = self.next_id
    self.pending[async_id] = {
        id = async_id,
        scheduler_id = id,
        name = request.name,
        arguments = request.arguments or {},
        deadline_ms = deadline_ms,
        state = "submitted",
        started_ms = started
    }
    -- Ensure the scheduler has dispatched the task so it can be completed later
    runtime.scheduler:poll()
    return async_id
end

---@param request table { capability, operation, arguments?, timeout_ms? }
---@return integer execution_id
---@return string? error_code
function AsyncTools:submit_storage(request)
    local runtime = self.runtime
    if runtime.state ~= "RUNNING" then
        error("Runtime must be RUNNING to submit async storage", 2)
    end
    if not runtime.scheduler then
        error("Runtime concurrency is not configured", 2)
    end

    local timeout_ms = validate_storage_request(request)
    local started = monotonic_ms(runtime)
    local deadline_ms = started + timeout_ms

    local scheduler_request = {
        runtime_kind = ASYNC_STORAGE_KIND,
        capability = request.capability,
        operation = request.operation,
        arguments = request.arguments or {},
        timeout_ms = timeout_ms
    }

    local id, err = runtime.scheduler:submit(
        scheduler_request,
        request.capability,
        deadline_ms,
        nil
    )
    if not id then
        return nil, err
    end

    self.next_id = self.next_id + 1
    local async_id = self.next_id
    self.pending[async_id] = {
        id = async_id,
        scheduler_id = id,
        capability = request.capability,
        operation = request.operation,
        arguments = request.arguments or {},
        deadline_ms = deadline_ms,
        state = "submitted",
        started_ms = started
    }
    -- Ensure the scheduler has dispatched the task so it can be completed later
    runtime.scheduler:poll()
    return async_id
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function AsyncTools:cancel(id)
    local entry = self.pending[id]
    if not entry then
        return false, "not_found"
    end
    if entry.state ~= "submitted" then
        return false, "not_pending"
    end
    -- Ensure the scheduler has dispatched the task before cancelling
    self.runtime.scheduler:poll()
    local ok, err = self.runtime.scheduler:cancel(entry.scheduler_id)
    if ok then
        -- Acknowledge the cancel so the scheduler can drop the task
        self.runtime.scheduler:acknowledge_cancel(entry.scheduler_id)
        entry.state = "cancelled"
        self.cancellation_events[#self.cancellation_events + 1] = {
            id = entry.id,
            name = entry.name,
            capability = entry.capability,
            reason = "CANCELLED"
        }
    end
    return ok, err
end

---@param id integer
---@param result any?
---@param failure any?
---@return boolean ok
---@return string? error_code
function AsyncTools:complete(id, result, failure)
    local entry = self.pending[id]
    if not entry then
        return false, "not_found"
    end
    if entry.state ~= "submitted" then
        return false, "not_pending"
    end
    -- Ensure the scheduler has dispatched the task before completing
    self.runtime.scheduler:poll()
    local scheduler_task = self.runtime.scheduler.tasks[entry.scheduler_id]
    if scheduler_task == nil then
        -- Task was already completed by the scheduler directly (e.g. timed out
        -- while WAITING_IO). It is already in a terminal state.
        entry.state = "completed"
        self.completed_events[#self.completed_events + 1] = {
            id = entry.id,
            name = entry.name,
            capability = entry.capability,
            state = entry.state or "completed",
            result = result
        }
        return true
    end
    local state, err = self.runtime.scheduler:complete(entry.scheduler_id, result, failure)
    if state == "SUCCEEDED" or state == "FAILED" or state == "TIMED_OUT" or state == "CANCELLED" then
        entry.state = "completed"
        self.completed_events[#self.completed_events + 1] = {
            id = entry.id,
            name = entry.name,
            capability = entry.capability,
            state = state,
            result = result
        }
        return true
    end
    return false, err
end

---@return table events { completions = {}, cancellations = {} }
function AsyncTools:poll()
    local completions = self.completed_events
    local cancellations = self.cancellation_events
    self.completed_events = {}
    self.cancellation_events = {}

    -- Clean up completed/cancelled entries from pending
    for id, entry in pairs(self.pending) do
        if entry.state == "completed" or entry.state == "cancelled" then
            self.pending[id] = nil
        end
    end

    return {
        completions = completions,
        cancellations = cancellations
    }
end

---@return table pending list
function AsyncTools:pending_list()
    local list = {}
    for _, entry in pairs(self.pending) do
        if entry.state == "submitted" then
            list[#list + 1] = {
                id = entry.id,
                name = entry.name,
                capability = entry.capability,
                deadline_ms = entry.deadline_ms,
                started_ms = entry.started_ms
            }
        end
    end
    table.sort(list, function(a, b)
        return a.id < b.id
    end)
    return list
end

return AsyncTools
