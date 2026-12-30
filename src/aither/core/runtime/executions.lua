local WorkerTransport = require("aither.transport.worker_pool")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")

local Executions = {}
local ASYNC_AGENT_STREAM = {}

local function ensure_scheduler(self, level)
    if not self.scheduler then
        error("Runtime concurrency is not configured", level or 4)
    end
    if self.state ~= "RUNNING" then
        error("Runtime must be RUNNING to manage executions", level or 4)
    end
end

local function copy_value(value, copies)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end
    copies = copies or {}
    if copies[value] then
        return copies[value]
    end
    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[copy_value(key, copies)] = copy_value(item, copies)
    end
    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end
    return copy
end

local function timeout_to_milliseconds(timeout, name)
    if not Validation.is_finite_positive_number(timeout) then
        error(name .. " must be a finite positive number", 4)
    end
    local timeout_ms = math.ceil(timeout * 1000)
    if timeout_ms > 4294967295 then
        error(name .. " exceeds the transport limit", 4)
    end
    return timeout_ms
end

local function ensure_worker_pool(self)
    if self.worker_pool then
        return
    end
    local concurrency = self.config.concurrency
    if not concurrency then
        error("Runtime concurrency is not configured", 4)
    end
    local transport = require("aither.transport.native")
    local worker_count = concurrency.worker_count
        or math.min(16, concurrency.max_in_flight)
    local max_pending_events = concurrency.max_pending_events
        or concurrency.max_in_flight + concurrency.max_queued
    -- A scheduler slot frees when the stream completes on the owner
    -- thread, but the native task behind it stays active until the
    -- worker observes EOF or the close cancellation. Sizing the pool
    -- at exactly max_in_flight therefore rejects replacement
    -- executions with transport QUEUE_FULL while completing tasks
    -- drain, even though the scheduler accepted them within its
    -- bounds. Twice max_in_flight bounds the overlap: at most
    -- max_in_flight started executions plus at most max_in_flight
    -- completing ones, with worker_count still bounding parallelism.
    self.worker_pool = transport.new_worker_pool(
        worker_count,
        concurrency.max_in_flight * 2,
        max_pending_events
    )
end

local function cancel_async_task(self, task)
    task.cancel_requested = true
    if task.native_id and self.worker_pool then
        self.worker_pool:cancel(task.native_id)
    end
    if task.stream then
        task.stream:close()
    end
end

---@param request table
---@param provider string
---@param deadline_ms integer Absolute monotonic deadline in milliseconds.
---@param agent_id integer?
---@return integer? execution_id
---@return string? error_code
function Executions.submit(self, request, provider, deadline_ms, agent_id)
    ensure_scheduler(self)
    if agent_id ~= nil then
        if not Validation.is_positive_integer(agent_id) then
            return self.scheduler:submit(request, provider, deadline_ms, agent_id)
        end
        if not self.aitherons then
            error("Aitheron management is not enabled; configure aitherons_enabled = true", 3)
        end
        if not self.aitherons:is_active(agent_id) then
            error("Aitheron is not active", 3)
        end
    end
    return self.scheduler:submit(request, provider, deadline_ms, agent_id)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return integer? execution_id
---@return string? error_code
function Executions.submit_aitheron_chat_stream(self, id, message, options)
    ensure_scheduler(self)
    if not self.aitherons then
        error("Aitheron management is not enabled; configure aitherons_enabled = true", 3)
    end
    if not Validation.is_positive_integer(id) then
        error("Aitheron identifier must be a positive integer", 3)
    end
    if not self.aitherons:is_active(id) then
        error("Aitheron is not active", 3)
    end
    -- The worker-transport check and the scheduler provider limit key
    -- follow the provider the Aitheron resolved, not the default: a
    -- named provider is queued under its declared name so
    -- concurrency.provider_limits can bound it separately.
    local provider, provider_name = self.aitherons:provider_for(id)
    if not provider
        or type(provider.chat_stream) ~= "function"
        or provider.supports_worker_transport ~= true then
        error("Configured chat provider does not support native worker-pool streaming", 3)
    end
    if options ~= nil and type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end
    if options and options.timeout ~= nil then
        timeout_to_milliseconds(options.timeout, "timeout")
    end
    if type(message) ~= "table"
        or message.role ~= "user"
        or (type(message.content) ~= "string" and type(message.content) ~= "table") then
        error("Agent chat requires a user message with string or structured content", 3)
    end
    options = copy_value(options or {})
    local total_timeout_ms = timeout_to_milliseconds(
        options.total_timeout or options.timeout or self.config.total_timeout,
        "total_timeout"
    )
    local deadline_ms = self.scheduler.clock() + total_timeout_ms
    local request = {
        runtime_kind = ASYNC_AGENT_STREAM,
        message = copy_value(message),
        options = options
    }
    ensure_worker_pool(self)
    local execution_id, error_code = self.scheduler:submit(
        request, provider_name or "chat", deadline_ms, id)
    if execution_id then
        self.async_stream_aitherons[execution_id] = id
    end
    return execution_id, error_code
end

---@return table events
function Executions.poll(self)
    ensure_scheduler(self)
    local output = {
        requests = {},
        cancellations = {},
        completions = {},
        stream_events = {}
    }

    local function finish_task(task, result, failure)
        -- A task may have already been completed by the scheduler (for example
        -- when a WAITING_IO task times out directly in cancel_task). In that
        -- case it is no longer tracked by the scheduler and must not be
        -- completed again.
        if not self.scheduler:has_task(task.id) then
            return nil, false
        end
        local state = self.scheduler:complete(task.id, result, failure)
        if state == "TIMED_OUT" then
            task.cancel_requested = true
            task.cancel_reason = state
        elseif state == "CANCELLED" then
            task.cancel_requested = true
            task.cancel_reason = state
        end
        return state, state == "SUCCEEDED" or state == "FAILED"
    end

    local function forget_task(task)
        if self.async_tasks[task.id] == task then
            self.async_tasks[task.id] = nil
        end
        -- A cancelled or timed-out task can surface again through a late
        -- transport event after its Aitheron already started a new chat;
        -- never clear the newer task's mapping.
        if self.async_agent_tasks[task.aitheron_id] == task.id then
            self.async_agent_tasks[task.aitheron_id] = nil
        end
    end

    local function append_terminal_event(task, event_type, failure)
        -- Cancellation and deadline expiry complete a waiting task
        -- directly in the scheduler, and the transport cancellation then
        -- resumes its coroutine, which ends or fails a second time. The
        -- first terminal event wins; later ones are the same outcome.
        if task.terminal_event_sent then
            return
        end
        task.terminal_event_sent = true
        self.async_stream_terminals_sent[task.id] = true
        local stream_event = {
            id = task.id,
            aitheron_id = task.aitheron_id,
            type = event_type
        }
        if failure ~= nil then
            stream_event.error = failure
        end
        output.stream_events[#output.stream_events + 1] = stream_event
    end

    local function complete_failed_task(task)
        -- A task the scheduler already completed directly (cancel or
        -- timeout while WAITING_IO) later surfaces its transport
        -- cancellation as a coroutine error; that is the terminal
        -- state already reported, not a new failure.
        if task.cancel_reason == "CANCELLED" then
            return "cancelled"
        end
        if task.cancel_reason == "TIMED_OUT" then
            return "timed_out"
        end
        local state = finish_task(task, nil, task.failure)
        if state == nil then
            -- Task was already completed by the scheduler directly (e.g.
            -- timed out while WAITING_IO). Its state was already set by the
            -- scheduler.
            state = task.state
        end
        if state == "TIMED_OUT" then
            return "timed_out"
        end
        if state == "CANCELLED" then
            return "cancelled"
        end
        return "failed"
    end

    local function resume_task(task)
        local ok, yielded, value = coroutine.resume(task.coroutine)
        if task.native_id and task.channel and not task.channel.terminal then
            self.native_tasks[task.native_id] = task
        end
        if not ok then
            task.failure = tostring(yielded)
            task.state = "finished"
            if task.stream then
                local close_ok, close_error = pcall(function()
                    task.stream:close()
                end)
                if not close_ok then
                    task.failure = task.failure
                        .. "; failed to close Agent chat stream: "
                        .. tostring(close_error)
                end
            end
            forget_task(task)
            local event_type = complete_failed_task(task)
            append_terminal_event(task, event_type, task.failure)
            return
        end

        if coroutine.status(task.coroutine) == "dead" then
            task.state = "finished"
            forget_task(task)
            -- Commit history before completing in the scheduler: a
            -- session store failure (for example allocation failure)
            -- must fail this execution terminally, not escape poll()
            -- after a SUCCEEDED completion was already queued. A task
            -- the scheduler already cancelled or timed out does not
            -- commit, matching the previous completion-first order.
            local commit_failure = nil
            local scheduler_task = self.scheduler.tasks[task.id]
            if task.stream and task.pending_event
                and scheduler_task
                and scheduler_task.state == "WAITING_IO"
                and scheduler_task.deadline_ms > self.scheduler.clock() then
                local commit_ok, commit_error = pcall(function()
                    task.stream:commit_history()
                end)
                if not commit_ok then
                    commit_failure = tostring(commit_error)
                end
            end
            local completion_state, accepted = finish_task(
                task,
                commit_failure == nil and task.result or nil,
                commit_failure)
            if accepted and completion_state == "SUCCEEDED" then
                if task.pending_event then
                    task.terminal_event_sent = true
                    self.async_stream_terminals_sent[task.id] = true
                    output.stream_events[#output.stream_events + 1] = {
                        id = task.id,
                        aitheron_id = task.aitheron_id,
                        event = task.pending_event
                    }
                    task.pending_event = nil
                end
            else
                task.cancel_requested = true
                if completion_state ~= nil then
                    task.cancel_reason = completion_state
                end
                local event_type
                local failure
                if completion_state == "TIMED_OUT" then
                    event_type = "timed_out"
                elseif completion_state == "CANCELLED" then
                    event_type = "cancelled"
                elseif completion_state == "FAILED"
                    and commit_failure ~= nil then
                    event_type = "failed"
                    failure = commit_failure
                else
                    event_type = "failed"
                    failure = "Scheduler returned unexpected completion state: "
                        .. tostring(completion_state)
                end
                if task.stream then
                    local close_ok, close_error = pcall(function()
                        task.stream:close()
                    end)
                    if not close_ok then
                        failure = (failure and failure .. "; " or "")
                            .. "Failed to close Agent chat stream: "
                            .. tostring(close_error)
                    end
                end
                append_terminal_event(task, event_type, failure)
            end
        elseif yielded == "io" then
            task.state = "waiting_io"
        elseif yielded == "sleep" then
            -- Retry backoff slice: park until the slice deadline, and
            -- resume early when cancellation or the execution deadline
            -- is processed so the sleep observes it promptly.
            task.state = "waiting_sleep"
            task.wake_ms = self.scheduler.clock()
                + (type(value) == "number" and value or 0)
        elseif yielded == "event" then
            if value.type == "tool_call_requested" then
                -- Park until the host delivers the result through
                -- submit_execution_tool_result, or the execution is
                -- cancelled or reaches its deadline.
                task.state = "waiting_host_tool"
                task.pending_host_call_id = value.id
            else
                task.state = "ready"
            end
            output.stream_events[#output.stream_events + 1] = {
                id = task.id,
                aitheron_id = task.aitheron_id,
                event = value
            }
        else
            task.failure = "Agent chat coroutine yielded an unsupported value"
            task.state = "finished"
            if task.stream then
                local close_ok, close_error = pcall(function()
                    task.stream:close()
                end)
                if not close_ok then
                    task.failure = task.failure
                        .. "; failed to close Agent chat stream: "
                        .. tostring(close_error)
                end
            end
            forget_task(task)
            local event_type = complete_failed_task(task)
            append_terminal_event(task, event_type, task.failure)
        end
    end

    local function start_task(execution)
        local request = execution.request
        if type(request) ~= "table" or request.runtime_kind ~= ASYNC_AGENT_STREAM then
            output.requests[#output.requests + 1] = execution
            return
        end

        local task = {
            id = execution.id,
            aitheron_id = execution.aitheron_id,
            deadline_ms = execution.deadline_ms,
            state = "ready",
            native_id = nil,
            cancel_requested = false
        }
        local remaining_ms = execution.deadline_ms - self.scheduler.clock()
        if remaining_ms <= 0 then
            local completion_state = finish_task(task, nil, "TIMED_OUT")
            local event_type = completion_state == "TIMED_OUT"
                and "timed_out"
                or completion_state == "CANCELLED" and "cancelled"
                or "failed"
            local failure = event_type == "failed"
                and ("Scheduler returned unexpected completion state: "
                    .. tostring(completion_state))
                or nil
            append_terminal_event(task, event_type, failure)
            return
        end
        self.async_tasks[task.id] = task
        self.async_agent_tasks[task.aitheron_id] = task.id
        local async_transport = WorkerTransport.new(self.worker_pool, task)
        local options = copy_value(request.options)
        local requested_total_timeout_ms = timeout_to_milliseconds(
            options.total_timeout or options.timeout or self.config.total_timeout,
            "total_timeout"
        )
        options.total_timeout = math.min(requested_total_timeout_ms, remaining_ms) / 1000
        options._aither_transport = async_transport
        -- The execution predicate is the cancellation source for every
        -- synchronous stretch of this turn, retry backoff included;
        -- without it the backoff sleep had no token to observe.
        options._aither_is_cancelled = async_transport.is_cancelled
        task.coroutine = coroutine.create(function()
            task.stream = self.aitherons:chat_stream_deferred(
                task.aitheron_id,
                request.message,
                options
            )
            while true do
                local event = task.stream:next()
                if event == nil then
                    return
                end
                if event.type == "completed" then
                    task.result = event.response
                    task.pending_event = event
                    return
                end
                coroutine.yield("event", event)
            end
        end)
        resume_task(task)
    end

    local function process_batch(batch)
        for _, cancellation in ipairs(batch.cancellations) do
            output.cancellations[#output.cancellations + 1] = cancellation
            local task = self.async_tasks[cancellation.id]
            if task then
                task.cancel_reason = cancellation.reason
                cancel_async_task(self, task)
            end
        end
        for _, completion in ipairs(batch.completions) do
            output.completions[#output.completions + 1] = completion
            local task = self.async_tasks[completion.id]
            if task then
                forget_task(task)
                task.cancel_requested = true
                task.cancel_reason = completion.state
                local event_type
                local failure
                if completion.state == "TIMED_OUT" then
                    event_type = "timed_out"
                elseif completion.state == "CANCELLED" then
                    event_type = "cancelled"
                else
                    event_type = "failed"
                    failure = "Scheduler returned unexpected completion state: "
                        .. tostring(completion.state)
                end
                if task.stream then
                    local close_ok, close_error = pcall(function()
                        task.stream:close()
                    end)
                    if not close_ok then
                        failure = (failure and failure .. "; " or "")
                            .. "Failed to close Agent chat stream: "
                            .. tostring(close_error)
                    end
                end
                append_terminal_event(task, event_type, failure)
            elseif self.async_stream_aitherons[completion.id] ~= nil
                and not self.async_stream_terminals_sent[completion.id] then
                -- The stream was cancelled or expired while queued, before
                -- its task ever started. It still owes the host exactly
                -- one terminal stream event.
                local event_type = "failed"
                local failure
                if completion.state == "TIMED_OUT" then
                    event_type = "timed_out"
                elseif completion.state == "CANCELLED" then
                    event_type = "cancelled"
                elseif completion.state == "FAILED" then
                    failure = completion.error
                else
                    failure = "Scheduler returned unexpected completion state: "
                        .. tostring(completion.state)
                end
                append_terminal_event({
                    id = completion.id,
                    aitheron_id = self.async_stream_aitherons[completion.id]
                }, event_type, failure)
            end
            self.async_stream_aitherons[completion.id] = nil
            self.async_stream_terminals_sent[completion.id] = nil
        end
        for _, execution in ipairs(batch.requests) do
            start_task(execution)
        end
    end

    local function resume_sleeping()
        local now_ms = self.scheduler.clock()
        local sleeping_ids = {}
        for id, task in pairs(self.async_tasks) do
            if task.state == "waiting_sleep"
                and (task.cancel_requested
                    or (task.wake_ms or 0) <= now_ms) then
                sleeping_ids[#sleeping_ids + 1] = id
            end
        end
        table.sort(sleeping_ids)
        for _, id in ipairs(sleeping_ids) do
            local task = self.async_tasks[id]
            if task and task.state == "waiting_sleep" then
                task.wake_ms = nil
                resume_task(task)
            end
        end
    end

    local batch = self.scheduler:poll()
    process_batch(batch)
    resume_sleeping()

    local ready_ids = {}
    for id, task in pairs(self.async_tasks) do
        if task.state == "ready" then
            ready_ids[#ready_ids + 1] = id
        end
    end
    table.sort(ready_ids)
    for _, id in ipairs(ready_ids) do
        local task = self.async_tasks[id]
        if task then
            resume_task(task)
        end
    end

    if self.worker_pool then
        for _, event in ipairs(self.worker_pool:poll()) do
            local task = self.native_tasks[event.id]
            if task and task.channel then
                if event.type == "data" then
                    task.channel:push(event.data)
                else
                    self.native_tasks[event.id] = nil
                    task.channel:finish(event.type, event.error)
                end
                if task.state == "waiting_io" then
                    resume_task(task)
                end
            end
        end
    end

    batch = self.scheduler:poll()
    process_batch(batch)
    resume_sleeping()
    return output
end

local function has_events(events)
    return #events.requests > 0
        or #events.cancellations > 0
        or #events.completions > 0
        or #events.stream_events > 0
end

-- Host projection of one poll batch, accumulated across the internal
-- polls of a single wait_for_host call. The async SDK coordinator reads
-- only completions (id, state, result, error), generic execution
-- requests and cancellations it must acknowledge, and
-- tool_call_requested stream events it must answer. Delta and terminal
-- stream events duplicate the completion, and completion aitheron_id
-- and provider have no host reader, so none of those cross the shim.
-- Direct Lua consumers keep the full wait_executions shape.
-- Chat responses are projected to the fields the SDK mapper reads
-- (message, model, finish_reason, usage, parsed); response id and
-- aitheron_id have no host reader. Results that are not chat responses
-- cross unchanged, so generic executions lose nothing.
local function project_result(result)
    if type(result) ~= "table"
        or type(result.message) ~= "table"
        or type(result.model) ~= "string" then
        return result
    end
    local projected = {
        message = result.message,
        model = result.model
    }
    if result.finish_reason ~= nil then
        projected.finish_reason = result.finish_reason
    end
    if result.usage ~= nil then
        projected.usage = result.usage
    end
    if result.parsed ~= nil then
        projected.parsed = result.parsed
    end
    return projected
end

local function project_host_events(events, projected)
    for _, completion in ipairs(events.completions) do
        local entry = {
            id = completion.id,
            state = completion.state
        }
        if completion.result ~= nil then
            entry.result = project_result(completion.result)
        end
        if completion.error ~= nil then
            entry.error = completion.error
        end
        projected.completions[#projected.completions + 1] = entry
    end
    if #events.requests > 0 then
        projected.requests = projected.requests or {}
        for _, request in ipairs(events.requests) do
            projected.requests[#projected.requests + 1] = request
        end
    end
    if #events.cancellations > 0 then
        projected.cancellations = projected.cancellations or {}
        for _, cancellation in ipairs(events.cancellations) do
            projected.cancellations[#projected.cancellations + 1] = cancellation
        end
    end
    for _, item in ipairs(events.stream_events) do
        if item.event and item.event.type == "tool_call_requested" then
            projected.stream_events = projected.stream_events or {}
            projected.stream_events[#projected.stream_events + 1] = {
                id = item.id,
                aitheron_id = item.aitheron_id,
                event = item.event
            }
        end
    end
    return #projected.completions > 0
        or projected.requests ~= nil
        or projected.cancellations ~= nil
        or projected.stream_events ~= nil
end

local function has_ready_task(self)
    for _, task in pairs(self.async_tasks) do
        if task.state == "ready" then
            return true
        end
    end
    return false
end

-- Shared parking loop behind wait and wait_for_host. collect(events)
-- folds one poll batch into the result and reports whether the result
-- is ready to return; batches that are not ready are consumed inside
-- the wait instead of round-tripping to the caller.
local function wait_loop(self, timeout_ms, collect)
    local started_ms = self.scheduler.clock()
    while true do
        local events = Executions.poll(self)
        local ready, result = collect(events)
        if ready or self.scheduler:is_idle() then
            return result
        end
        local now_ms = self.scheduler.clock()
        local park_ms = nil
        if timeout_ms ~= nil then
            park_ms = timeout_ms - (now_ms - started_ms)
            if park_ms <= 0 then
                return result
            end
        end
        -- poll() resumes tasks ready before worker events but does not
        -- resume a task that became ready while processing a worker
        -- event until the next poll. Consuming a projected delta batch
        -- here therefore leaves that task ready; parking on the worker
        -- pool would wait for an event that was already consumed (or
        -- never comes again) until the slice timeout. Drain it now
        -- instead, while the timeout above still bounds the wait.
        local progressed = #events.stream_events > 0 or has_ready_task(self)
        if not progressed then
            local deadline_ms = self.scheduler:next_deadline_ms()
            if deadline_ms ~= nil then
                local until_deadline_ms = deadline_ms - now_ms
                if until_deadline_ms <= 0 then
                    -- poll above already advanced expiry. A deadline at or
                    -- before now with no events means progress now needs an
                    -- owner-thread call (for example acknowledging a cancel),
                    -- so return instead of parking or spinning.
                    return result
                elseif park_ms == nil or until_deadline_ms < park_ms then
                    park_ms = until_deadline_ms
                end
            end
            for _, task in pairs(self.async_tasks) do
                if task.state == "waiting_sleep" and task.wake_ms ~= nil then
                    local until_wake_ms = task.wake_ms - now_ms
                    if until_wake_ms <= 0 then
                        park_ms = 0
                    elseif park_ms == nil or until_wake_ms < park_ms then
                        park_ms = until_wake_ms
                    end
                end
            end
            if park_ms == nil then
                -- No timeout and no deadline to wake for: nothing can arrive
                -- while the owner thread is parked.
                return result
            end
            if park_ms > 0 then
                if self.worker_pool and type(self.worker_pool.wait) == "function" then
                    self.worker_pool:wait(park_ms)
                else
                    -- No native pool: the only wakeup left is the deadline
                    -- itself, because cancellation and host tool results are
                    -- issued from this same owner thread.
                    local transport = require("aither.transport.native")
                    if type(transport.sleep_ms) ~= "function" then
                        return result
                    end
                    transport.sleep_ms(park_ms)
                end
            end
        end
    end
end

local function validate_wait_timeout(timeout_ms)
    if timeout_ms ~= nil
        and (not Validation.is_non_negative_integer(timeout_ms)
            or timeout_ms > 4294967295) then
        error("wait_executions timeout_ms must be a non-negative integer", 4)
    end
end

--- Blocking form of poll: parks the owner thread until execution events
--- are available, the nearest execution deadline approaches, or
--- timeout_ms expires, then returns the same event table as poll.
--- A nil timeout_ms waits until the next event or deadline; with no
--- execution in flight it returns immediately instead of parking.
--- Cancellation and host tool results are owner-thread calls, so a host
--- that must issue them while executions run should pass a bounded
--- timeout_ms; the wait never parks past the nearest deadline, so total
--- deadlines are still enforced while parked.
---@param timeout_ms integer?
---@return table events
function Executions.wait(self, timeout_ms)
    ensure_scheduler(self)
    validate_wait_timeout(timeout_ms)
    return wait_loop(self, timeout_ms, function(events)
        return has_events(events), events
    end)
end

--- Host-projected blocking wait for SDK coordinators. Parks like wait,
--- but consumes poll batches that carry nothing the host reads (stream
--- deltas and terminal events duplicating completions) inside the wait,
--- and returns only completions projected to id/state/result/error,
--- generic requests and cancellations when present, and
--- tool_call_requested stream events. Empty batches never return to the
--- caller before the timeout, so the shim converts one projected table
--- per host-visible outcome instead of one full table per wakeup.
--- wait_executions keeps the full shape for direct Lua consumers.
---@param timeout_ms integer?
---@return table events
function Executions.wait_for_host(self, timeout_ms)
    ensure_scheduler(self)
    validate_wait_timeout(timeout_ms)
    local projected = { completions = {} }
    return wait_loop(self, timeout_ms, function(events)
        return project_host_events(events, projected), projected
    end)
end

---@param id integer
---@param result any
---@param failure any?
function Executions.complete(self, id, result, failure)
    ensure_scheduler(self)
    if self.async_tasks[id] then
        error("Runtime-managed Agent streams complete through poll_executions", 3)
    end
    self.scheduler:complete(id, result, failure)
end

--- Deliver a host tool result to a scheduled Aitheron chat stream that
--- emitted a tool_call_requested stream event. The stream resumes on the
--- next poll_executions call.
---@param id integer Execution identifier from submit_aitheron_chat_stream.
---@param call_id string Host tool call identifier from the stream event.
---@param envelope table { ok = boolean, result = any?, error = table? }
---@return boolean accepted
function Executions.submit_tool_result(self, id, call_id, envelope)
    ensure_scheduler(self)
    local task = self.async_tasks[id]
    if not task or task.state ~= "waiting_host_tool" then
        error("Execution has no pending host tool call", 3)
    end
    if task.pending_host_call_id ~= call_id then
        error("host_tool_call_id_mismatch: result does not match the pending call", 3)
    end
    local accepted = task.stream:submit_tool_result(call_id, envelope)
    task.pending_host_call_id = nil
    task.state = "ready"
    return accepted
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function Executions.cancel(self, id)
    ensure_scheduler(self)
    local cancelled, error_code = self.scheduler:cancel(id)
    if cancelled then
        local task = self.async_tasks[id]
        if task then
            task.cancel_reason = "CANCELLED"
            cancel_async_task(self, task)
        end
    end
    return cancelled, error_code
end

---@param id integer
function Executions.acknowledge_cancel(self, id)
    ensure_scheduler(self)
    if self.async_tasks[id] then
        error("Runtime-managed Agent stream cancellation is acknowledged by its transport", 3)
    end
    self.scheduler:acknowledge_cancel(id)
end

function Executions.close_worker_pool(self)
    if self.worker_pool then
        self.worker_pool:close()
        self.worker_pool = nil
        self.native_tasks = {}
    end
end

function Executions.concurrency_diagnostics(self)
    ensure_scheduler(self)
    if not self.worker_pool then
        return {
            workers_busy = 0,
            pool_queued = 0,
            queue_wait_ms = {
                average = 0,
                maximum = 0,
                samples = 0
            }
        }
    end
    return self.worker_pool:stats()
end

return Executions
