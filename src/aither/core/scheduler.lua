local Scheduler = {}
local ProviderQueues = require("aither.core.scheduler.provider_queue")
local Validation = require("aither.utils.validation")

---@alias AitherSchedulerTaskState "QUEUED"|"WAITING_IO"|"CANCELLING"|"SUCCEEDED"|"FAILED"|"CANCELLED"|"TIMED_OUT"

---@class AitherSchedulerTask
---@field id integer
---@field agent_id integer?
---@field provider string
---@field request table
---@field deadline_ms integer
---@field state AitherSchedulerTaskState
---@field request_delivered boolean
---@field queue_index integer?
---@field cancel_reason "CANCELLED"|"TIMED_OUT"?
---@field on_finish AitherSchedulerFinish?

--- Receives the terminal state of an execution whose events are not delivered
--- through poll(). It must not call back into the scheduler.
---@alias AitherSchedulerFinish fun(state: AitherSchedulerTaskState, result: any, failure: any)

---@class AitherScheduler
---@field max_in_flight integer
---@field max_queued integer
---@field max_pending_events integer
---@field provider_limits table<string, integer>
---@field clock fun(): integer
---@field next_id integer
---@field tasks table<integer, AitherSchedulerTask>
---@field agent_tasks table<integer, integer>
---@field provider_queues AitherProviderQueues
---@field requests integer[]
---@field cancellations table[]
---@field completions table[]
---@field queued_count integer
---@field in_flight_count integer
---@field submit fun(self: AitherScheduler, request: table, provider: string, deadline_ms: integer, agent_id: integer?, on_finish: AitherSchedulerFinish?): integer?, string?
---@field advance fun(self: AitherScheduler)
---@field is_dispatched fun(self: AitherScheduler, id: integer): boolean
---@field pending_count fun(self: AitherScheduler): integer
---@field poll fun(self: AitherScheduler): table
---@field complete fun(self: AitherScheduler, id: integer, result: any, failure: any?): AitherSchedulerTaskState?
---@field cancel fun(self: AitherScheduler, id: integer): boolean, string?
---@field acknowledge_cancel fun(self: AitherScheduler, id: integer)
---@field has_agent_task fun(self: AitherScheduler, agent_id: integer): boolean
---@field has_task fun(self: AitherScheduler, id: integer): boolean
---@field task_ids fun(self: AitherScheduler): integer[]
---@field is_idle fun(self: AitherScheduler): boolean
---@field next_deadline_ms fun(self: AitherScheduler): integer?
local RuntimeScheduler = {}
RuntimeScheduler.__index = RuntimeScheduler

local function validate_positive_integer(value, name)
    if not Validation.is_positive_integer(value) then
        error(name .. " must be a positive integer", 3)
    end
end

local function validate_provider_limits(limits)
    if type(limits) ~= "table" then
        error("provider_limits must be a table", 3)
    end
    for provider, limit in pairs(limits) do
        if type(provider) ~= "string" or provider == "" then
            error("provider_limits keys must be non-empty strings", 3)
        end
        validate_positive_integer(limit, "provider limit")
    end
end

---@param self AitherScheduler
---@return integer
local function now_ms(self)
    local value = self.clock()
    if not Validation.is_non_negative_integer(value) then
        error("scheduler clock must return a non-negative integer", 3)
    end
    return value
end

---@param self AitherScheduler
local function release_idle_tables(self)
    if self.queued_count == 0 and self.in_flight_count == 0 then
        self.tasks = {}
        self.agent_tasks = {}
        self.provider_queues:clear()
        self.requests = {}
        self.cancellations = {}
    end
end

---@param self AitherScheduler
---@param task AitherSchedulerTask
---@param state AitherSchedulerTaskState
---@param result any?
---@param failure any?
local function finish_task(self, task, state, result, failure)
    if task.state == "QUEUED" then
        self.queued_count = self.queued_count - 1
        self.provider_queues:remove_queued(task, self.tasks)
    elseif task.state == "WAITING_IO" or task.state == "CANCELLING" then
        self.in_flight_count = self.in_flight_count - 1
        self.provider_queues:finish(task.provider, self.tasks)
    else
        error("Cannot finish an execution in state " .. tostring(task.state), 2)
    end

    task.state = state
    self.tasks[task.id] = nil
    if task.agent_id ~= nil and self.agent_tasks[task.agent_id] == task.id then
        self.agent_tasks[task.agent_id] = nil
    end

    if task.on_finish then
        release_idle_tables(self)
        task.on_finish(state, result, failure)
        return state
    end

    local event = {
        id = task.id,
        aitheron_id = task.agent_id,
        provider = task.provider,
        state = state
    }
    if result ~= nil then
        event.result = result
    end
    if failure ~= nil then
        event.error = failure
    end
    self.completions[#self.completions + 1] = event
    release_idle_tables(self)
    return state
end

---@param self AitherScheduler
---@param task AitherSchedulerTask
---@param reason "CANCELLED"|"TIMED_OUT"
local function cancel_task(self, task, reason)
    -- Self-delivered executions have no consumer to acknowledge a cancel.
    if task.on_finish
        or task.state == "QUEUED"
        or not task.request_delivered then
        finish_task(self, task, reason)
        return
    end
    -- Agent streams cannot be acknowledged via acknowledge_cancel (it errors
    -- for Runtime-managed streams), so complete directly instead of
    -- stranding the task in CANCELLING forever. Direct executions (no
    -- agent_id) keep the normal CANCELLING path.
    if (reason == "TIMED_OUT" or reason == "CANCELLED")
        and task.state == "WAITING_IO"
        and task.agent_id ~= nil then
        finish_task(self, task, reason)
        return
    end
    if task.state == "CANCELLING" then
        return
    end

    task.state = "CANCELLING"
    task.cancel_reason = reason
    self.cancellations[#self.cancellations + 1] = {
        id = task.id,
        aitheron_id = task.agent_id,
        provider = task.provider,
        reason = reason
    }
end

---@param self AitherScheduler
---@param now_ms integer
local function dispatch(self, now_ms)
    while self.in_flight_count < self.max_in_flight do
        local task = self.provider_queues:next(self.tasks)
        if not task then
            return
        end
        if task.deadline_ms <= now_ms then
            finish_task(self, task, "TIMED_OUT")
        else
            self.provider_queues:admit(task, self.tasks)
            task.state = "WAITING_IO"
            self.queued_count = self.queued_count - 1
            self.in_flight_count = self.in_flight_count + 1
            if task.on_finish then
                task.request_delivered = true
            else
                self.requests[#self.requests + 1] = task.id
            end
        end
    end
end

local function drain_requests(self)
    local events = {}
    for _, id in ipairs(self.requests) do
        local task = self.tasks[id]
        if task and task.state == "WAITING_IO" then
            task.request_delivered = true
            events[#events + 1] = {
                id = task.id,
                aitheron_id = task.agent_id,
                provider = task.provider,
                request = task.request,
                deadline_ms = task.deadline_ms
            }
        end
    end
    self.requests = {}
    return events
end

local function drain_completions(self)
    local events = self.completions
    self.completions = {}
    return events
end

local function drain_cancellations(self)
    local events = {}
    for _, event in ipairs(self.cancellations) do
        local task = self.tasks[event.id]
        if task and task.state == "CANCELLING" then
            events[#events + 1] = event
        end
    end
    self.cancellations = {}
    return events
end

---@class AitherSchedulerOptions
---@field max_in_flight integer
---@field max_queued integer
---@field max_pending_events integer?
---@field provider_limits table<string, integer>?
---@field clock fun(): integer

---@param options AitherSchedulerOptions
---@return AitherScheduler
function Scheduler.new(options)
    if type(options) ~= "table" then
        error("scheduler options must be a table", 2)
    end
    validate_positive_integer(options.max_in_flight, "max_in_flight")
    if not Validation.is_non_negative_integer(options.max_queued) then
        error("max_queued must be a non-negative integer", 2)
    end
    local provider_limits = options.provider_limits or {}
    validate_provider_limits(provider_limits)
    if type(options.clock) ~= "function" then
        error("scheduler clock must be a monotonic function", 2)
    end

    local max_pending_events = options.max_pending_events
        or options.max_in_flight + options.max_queued
    validate_positive_integer(max_pending_events, "max_pending_events")

    return setmetatable({
        max_in_flight = options.max_in_flight,
        max_queued = options.max_queued,
        max_pending_events = max_pending_events,
        provider_limits = provider_limits,
        clock = options.clock,
        next_id = 0,
        tasks = {},
        agent_tasks = {},
        provider_queues = ProviderQueues.new(provider_limits, options.max_in_flight),
        queued_count = 0,
        in_flight_count = 0,
        requests = {},
        cancellations = {},
        completions = {}
    }, RuntimeScheduler)
end

---@param request table
---@param provider string
---@param deadline_ms integer
---@param agent_id integer?
---@param on_finish AitherSchedulerFinish? Keeps this execution out of poll().
---@return integer? id
---@return string? error_code
function RuntimeScheduler:submit(request, provider, deadline_ms, agent_id, on_finish)
    if type(request) ~= "table" then
        error("execution request must be a table", 2)
    end
    if type(provider) ~= "string" or provider == "" then
        error("execution provider must be a non-empty string", 2)
    end
    validate_positive_integer(deadline_ms, "deadline_ms")
    if agent_id ~= nil then
        validate_positive_integer(agent_id, "aitheron_id")
        if self.agent_tasks[agent_id] then
            return nil, "AGENT_BUSY"
        end
    end
    local current_time = now_ms(self)
    if deadline_ms <= current_time then
        return nil, "TIMED_OUT"
    end
    local has_capacity = self.in_flight_count < self.max_in_flight
        and self.provider_queues:can_start(provider)
    if not has_capacity and self.queued_count >= self.max_queued then
        return nil, "QUEUE_FULL"
    end
    if #self.completions + self.queued_count + self.in_flight_count
        >= self.max_pending_events then
        return nil, "EVENT_BUFFER_FULL"
    end

    self.next_id = self.next_id + 1
    local task = {
        id = self.next_id,
        agent_id = agent_id,
        provider = provider,
        request = request,
        deadline_ms = deadline_ms,
        state = "QUEUED",
        request_delivered = false,
        on_finish = on_finish
    }
    self.tasks[task.id] = task
    if agent_id ~= nil then
        self.agent_tasks[agent_id] = task.id
    end

    self.queued_count = self.queued_count + 1
    self.provider_queues:enqueue(task)

    dispatch(self, current_time)
    if task.state == "QUEUED" and self.queued_count > self.max_queued then
        self.tasks[task.id] = nil
        self.queued_count = self.queued_count - 1
        self.provider_queues:remove_queued(task, self.tasks)
        if agent_id ~= nil then
            self.agent_tasks[agent_id] = nil
        end
        release_idle_tables(self)
        return nil, "QUEUE_FULL"
    end

    return task.id
end

--- Expire overdue executions and dispatch queued ones. Pending events stay
--- buffered for the next poll().
function RuntimeScheduler:advance()
    local current_time = now_ms(self)
    local expired_ids = {}
    for id, task in pairs(self.tasks) do
        if task.deadline_ms <= current_time then
            expired_ids[#expired_ids + 1] = id
        end
    end
    for _, id in ipairs(expired_ids) do
        local task = self.tasks[id]
        if task then
            cancel_task(self, task, "TIMED_OUT")
        end
    end

    dispatch(self, current_time)
end

---@return table events
function RuntimeScheduler:poll()
    self:advance()
    return {
        requests = drain_requests(self),
        cancellations = drain_cancellations(self),
        completions = drain_completions(self)
    }
end

---@param id integer
---@param result any
---@param failure any?
---@return AitherSchedulerTaskState completion_state
function RuntimeScheduler:complete(id, result, failure)
    local task = self.tasks[id]
    if not task
        or (task.state ~= "WAITING_IO" and task.state ~= "CANCELLING")
        or not task.request_delivered then
        error("execution is not awaiting an I/O completion", 2)
    end

    local current_time = now_ms(self)
    local completion_state
    if task.state == "CANCELLING" then
        completion_state = finish_task(self, task, task.cancel_reason)
    elseif task.deadline_ms <= current_time then
        completion_state = finish_task(self, task, "TIMED_OUT")
    elseif failure ~= nil then
        completion_state = finish_task(self, task, "FAILED", nil, failure)
    else
        completion_state = finish_task(self, task, "SUCCEEDED", result)
    end
    dispatch(self, current_time)
    return completion_state
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function RuntimeScheduler:cancel(id)
    local task = self.tasks[id]
    if not task then
        return false, "NOT_FOUND"
    end
    cancel_task(self, task, "CANCELLED")
    dispatch(self, now_ms(self))
    return true
end

---@param id integer
function RuntimeScheduler:acknowledge_cancel(id)
    local task = self.tasks[id]
    if not task or task.state ~= "CANCELLING" then
        -- Task was already completed directly (e.g. cancelled while WAITING_IO).
        -- Nothing to acknowledge.
        return
    end
    finish_task(self, task, task.cancel_reason)
    dispatch(self, now_ms(self))
end

---@param agent_id integer
---@return boolean
function RuntimeScheduler:has_agent_task(agent_id)
    return self.agent_tasks[agent_id] ~= nil
end

function RuntimeScheduler:has_aitheron_task(aitheron_id)
    return self.agent_tasks[aitheron_id] ~= nil
end

--- Whether the execution has not reached a terminal state yet.
---@param id integer
---@return boolean
function RuntimeScheduler:has_task(id)
    return self.tasks[id] ~= nil
end

--- Whether the execution holds an in-flight slot and can be completed.
---@param id integer
---@return boolean
function RuntimeScheduler:is_dispatched(id)
    local task = self.tasks[id]
    return task ~= nil and task.state == "WAITING_IO"
end

--- Executions and buffered completions counted against max_pending_events.
---@return integer
function RuntimeScheduler:pending_count()
    return #self.completions + self.queued_count + self.in_flight_count
end

--- Snapshot of unfinished execution identifiers, safe to iterate while
--- cancelling.
---@return integer[]
function RuntimeScheduler:task_ids()
    local ids = {}
    for id in pairs(self.tasks) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    return ids
end

--- Earliest deadline among unfinished executions, or nil when none are
--- tracked. A blocking wait parks no longer than this so deadline expiry
--- is enforced while parked.
---@return integer?
function RuntimeScheduler:next_deadline_ms()
    local earliest = nil
    for _, task in pairs(self.tasks) do
        if earliest == nil or task.deadline_ms < earliest then
            earliest = task.deadline_ms
        end
    end
    return earliest
end

---@return boolean
function RuntimeScheduler:is_idle()
    return self.queued_count == 0
        and self.in_flight_count == 0
        and #self.requests == 0
        and #self.cancellations == 0
        and #self.completions == 0
end

return Scheduler
