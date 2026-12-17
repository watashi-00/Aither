-- Deterministic interleaved stress test (issue #149).
--
-- Aitheron chat streams, async host tools, async storage operations and
-- direct passive executions share one scheduler with tight in-flight,
-- queued and per-provider limits. A seeded PRNG interleaves submissions,
-- completions, failures, cancellations, host tool results, transport
-- deliveries and virtual-clock advances, so slow, failing and hanging
-- providers race deadlines and random cancellation without any wall-clock
-- timing: the only clock is virtual and every wait is an explicit driver
-- action. A failure prints the seed; replay it with
-- AITHER_STRESS_SEED=<seed> and the same round count.
--
-- Invariants asserted throughout and after draining:
--   * every accepted execution reaches exactly one terminal state;
--   * every accepted chat stream emits exactly one terminal stream event;
--   * in-flight and queued counts never exceed their limits and return
--     to zero, with no Aitheron left busy;
--   * history and the session store gain exactly the succeeded turns,
--     each exactly once;
--   * shutdown (cancel and bounded drain) with work in flight releases
--     the worker pool and still delivers one terminal event per
--     accepted execution.
--
-- The default run is the short CI profile (3 rounds). Set
-- AITHER_STRESS_ROUNDS to a larger value for a long local soak; see
-- docs/testing.md.

local now_ms = 100000
local clock_auto_advance_ms = 0
local pools = {}

local function new_pool()
    local pool = {
        next_id = 0,
        pending = {}, -- native id -> { seq = integer }
        queued_events = {},
        closed = false,
        close_count = 0
    }
    function pool:submit(_, _, request)
        self.next_id = self.next_id + 1
        local seq = tonumber(tostring(request):match("stress%-pool:(%d+)"))
        self.pending[self.next_id] = { seq = seq }
        return self.next_id
    end
    function pool:cancel(id)
        if self.pending[id] then
            self.pending[id] = nil
            self.queued_events[#self.queued_events + 1] = {
                id = id,
                type = "cancelled"
            }
        end
        return true
    end
    function pool:poll()
        local events = self.queued_events
        self.queued_events = {}
        return events
    end
    function pool:deliver(id, event_type, data)
        if not self.pending[id] then
            return false
        end
        self.pending[id] = nil
        self.queued_events[#self.queued_events + 1] = {
            id = id,
            type = event_type,
            data = data,
            error = event_type == "failed" and "transport boom" or nil
        }
        return true
    end
    function pool:pending_ids()
        local ids = {}
        for id in pairs(self.pending) do
            ids[#ids + 1] = id
        end
        table.sort(ids)
        return ids
    end
    function pool:stats()
        return {
            workers_busy = 0,
            pool_queued = 0,
            queue_wait_ms = { average = 0, maximum = 0, samples = 0 }
        }
    end
    function pool:close()
        self.closed = true
        self.close_count = self.close_count + 1
    end
    pools[#pools + 1] = pool
    return pool
end

package.preload["aither.transport._native"] = function()
    return {
        monotonic_ms = function()
            now_ms = now_ms + clock_auto_advance_ms
            return now_ms
        end,
        sleep_ms = function(milliseconds)
            now_ms = now_ms + milliseconds
        end,
        new_worker_pool = function()
            return new_pool()
        end
    }
end

local Aither = require("aither")
local MemorySessionStore = require("aither.providers.memory.session_store")

local base_seed = tonumber(os.getenv("AITHER_STRESS_SEED")) or 149149
local rounds = tonumber(os.getenv("AITHER_STRESS_ROUNDS")) or 3
assert(rounds >= 1 and rounds == math.floor(rounds),
    "AITHER_STRESS_ROUNDS must be a positive integer")
print(string.format(
    "interleaved stress: seed=%d rounds=%d (replay: "
        .. "AITHER_STRESS_SEED=%d AITHER_STRESS_ROUNDS=%d)",
    base_seed, rounds, base_seed, rounds))

-- SplitMix64: deterministic across platforms because Lua integers wrap.
local function new_rng(seed)
    local state = seed
    local rng = {}
    function rng:next()
        state = state + 0x9E3779B97F4A7C15
        local z = state
        z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ~ (z >> 27)) * 0x94D049BB133111EB
        return z ~ (z >> 31)
    end
    function rng:int(low, high)
        local span = high - low + 1
        return low + ((self:next() >> 11) % span)
    end
    function rng:chance(percent)
        return self:int(1, 100) <= percent
    end
    function rng:pick(list)
        return list[self:int(1, #list)]
    end
    return rng
end

local function check(condition, message)
    if not condition then
        error("stress invariant violated: " .. message, 2)
    end
end

-- Provider whose behavior is encoded in the user message:
-- "op:<seq>:<behavior>". Hanging behaviors block on the worker transport
-- until the driver delivers data, a failure, a cancellation or a deadline.
local function new_provider(stats)
    local function parse(messages)
        for index = #messages, 1, -1 do
            local message = messages[index]
            if message.role == "user" and type(message.content) == "string" then
                local seq, behavior = message.content:match("^op:(%d+):([%w_]+)$")
                if seq then
                    return tonumber(seq), behavior
                end
            end
        end
        return nil, nil
    end

    local function completed(content, tool_calls)
        local returned = false
        return {
            next = function()
                if returned then
                    return nil
                end
                returned = true
                return {
                    type = "completed",
                    response = {
                        model = "stress-fake",
                        finish_reason = tool_calls and "tool_calls" or "stop",
                        message = {
                            role = "assistant",
                            content = content,
                            tool_calls = tool_calls
                        }
                    }
                }
            end,
            close = function() end
        }
    end

    return {
        supports_tools = true,
        supports_worker_transport = true,
        chat = function()
            error("scheduled stress streams must use chat_stream")
        end,
        chat_stream = function(_, messages, options)
            local seq, behavior = parse(messages)
            check(seq ~= nil, "provider received an unmarked message")
            stats.provider_calls[seq] = (stats.provider_calls[seq] or 0) + 1
            local last = messages[#messages]
            if last.role == "tool" then
                return completed("after-tool:" .. seq)
            end
            if behavior == "ok" then
                local step = 0
                return {
                    next = function()
                        step = step + 1
                        if step <= 2 then
                            return { type = "delta", content = "d" .. step }
                        elseif step == 3 then
                            return {
                                type = "completed",
                                response = {
                                    model = "stress-fake",
                                    finish_reason = "stop",
                                    message = {
                                        role = "assistant",
                                        content = "done:" .. seq
                                    }
                                }
                            }
                        end
                        return nil
                    end,
                    close = function() end
                }
            elseif behavior == "tool" or behavior == "tool_fail" then
                return completed("", {
                    {
                        id = "call-" .. seq,
                        name = "local_lookup",
                        arguments = { seq = seq, fail = behavior == "tool_fail" }
                    }
                })
            elseif behavior == "host_tool" then
                return completed("", {
                    {
                        id = "call-" .. seq,
                        name = "host_lookup",
                        arguments = { seq = seq }
                    }
                })
            elseif behavior == "fail" then
                local step = 0
                return {
                    next = function()
                        step = step + 1
                        if step == 1 then
                            return { type = "delta", content = "partial" }
                        end
                        error("provider boom " .. seq)
                    end,
                    close = function() end
                }
            elseif behavior == "fail_early" then
                error("provider refused " .. seq)
            elseif behavior == "hang" then
                local channel = options._aither_transport.open_tcp(
                    "provider.test", 80, 60000, 60000, nil, 1024)
                channel:send("stress-pool:" .. seq)
                local delivered = false
                return {
                    next = function()
                        if not delivered then
                            channel:receive(64)
                            delivered = true
                            return { type = "delta", content = "late" }
                        end
                        return {
                            type = "completed",
                            response = {
                                model = "stress-fake",
                                finish_reason = "stop",
                                message = {
                                    role = "assistant",
                                    content = "done:" .. seq
                                }
                            }
                        }
                    end,
                    close = function()
                        stats.stream_closes[seq] =
                            (stats.stream_closes[seq] or 0) + 1
                        channel:close()
                    end
                }
            end
            error("unknown stress behavior " .. tostring(behavior))
        end
    }
end

local CHAT_BEHAVIORS = {
    "ok", "ok", "ok", "tool", "tool", "tool_fail", "host_tool",
    "host_tool", "fail", "fail_early", "hang", "hang", "hang"
}

local function run_round(round, seed)
    local rng = new_rng(seed)
    now_ms = 100000
    clock_auto_advance_ms = 0
    local stats = { provider_calls = {}, stream_closes = {} }

    local max_in_flight = rng:int(3, 6)
    local max_queued = rng:int(4, 10)
    local aitheron_count = rng:int(4, 6)
    local op_total = rng:int(160, 220)

    local store = MemorySessionStore.new()
    local appends = {}
    local counting_store = {
        load = function(_, session_id, options)
            return store:load(session_id, options)
        end,
        append_turn = function(_, session_id, user, assistant, options, tools)
            appends[#appends + 1] = user.content
            return store:append_turn(session_id, user, assistant, options, tools)
        end,
        clear = function(_, session_id, options)
            return store:clear(session_id, options)
        end,
        delete = function(_, session_id, options)
            return store:delete(session_id, options)
        end,
        close = function() end
    }

    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = aitheron_count,
        max_aitheron_history_turns = 10000,
        debug = false,
        timeout = 30,
        total_timeout = 30,
        chat_provider = new_provider(stats),
        session_store = counting_store,
        tools = {
            allow = { "local_lookup", "host_lookup" },
            host = {
                {
                    name = "host_lookup",
                    input_schema = { type = "object" },
                    timeout_ms = 60000
                }
            }
        },
        concurrency = {
            max_in_flight = max_in_flight,
            max_queued = max_queued,
            max_pending_events = 4096,
            provider_limits = {
                chat = rng:int(2, 3),
                host_tool = 2,
                session_store = 1,
                vector_store = 2,
                direct = 2
            }
        }
    })
    runtime:register_tool({
        name = "local_lookup",
        input_schema = { type = "object" },
        handler = function(arguments)
            if arguments.fail then
                error("local tool boom")
            end
            return "looked-up:" .. tostring(arguments.seq)
        end
    })
    runtime:start()
    local pool = nil -- created lazily by the first chat stream

    local aitherons = {}
    for index = 1, aitheron_count do
        aitherons[index] = runtime:create_aitheron({
            name = "stress-" .. index,
            session_id = "stress-session-" .. index
        })
    end

    local ops = {} -- seq -> op record
    local by_execution = {} -- scheduler execution id -> op (chat and direct)
    local by_async = {} -- async tool/storage id -> op
    local accepted = 0
    local terminal = 0
    local rejected = {}
    local succeeded_chats = {} -- aitheron id -> expected history messages
    local expected_appends = 0
    local host_requests = {} -- execution id -> call id awaiting a result
    local host_results_accepted = 0
    local direct_cancellations = {} -- execution id -> true awaiting ack

    local function record_terminal(op, state)
        check(op.terminal_count == 0,
            "op " .. op.seq .. " (" .. op.kind .. ") got a second terminal "
                .. state .. " after " .. tostring(op.state))
        op.terminal_count = 1
        op.state = state
        terminal = terminal + 1
        if op.execution_id then
            host_requests[op.execution_id] = nil
            direct_cancellations[op.execution_id] = nil
        end
        if op.kind == "chat" and state == "SUCCEEDED" then
            local messages = (op.behavior == "tool"
                or op.behavior == "tool_fail"
                or op.behavior == "host_tool") and 4 or 2
            succeeded_chats[op.aitheron_id] =
                (succeeded_chats[op.aitheron_id] or 0) + messages
            expected_appends = expected_appends + 1
        end
    end

    local function process_async_events()
        local async_events = runtime:poll_async_tools()
        local count = #async_events.completions + #async_events.cancellations
        for _, completion in ipairs(async_events.completions) do
            local op = by_async[completion.id]
            check(op ~= nil, "async completion for unknown id " .. completion.id)
            record_terminal(op, completion.state)
        end
        for _, cancellation in ipairs(async_events.cancellations) do
            local op = by_async[cancellation.id]
            check(op ~= nil, "async cancellation for unknown id " .. cancellation.id)
            record_terminal(op, "CANCELLED")
        end
        return count
    end

    local function process_events_cycle()
        -- Polling one channel advances the scheduler and can expire work
        -- owned by the other channel. Drain async, executions, then async
        -- again at the same virtual instant so no terminal stays buffered
        -- between the two channels.
        local count = process_async_events()
        local events = runtime:poll_executions()
        count = count + #events.requests + #events.cancellations
            + #events.completions + #events.stream_events
        pool = pool or pools[#pools]
        for _, request in ipairs(events.requests) do
            local op = by_execution[request.id]
            check(op ~= nil and op.kind == "direct",
                "request delivered for unknown execution " .. request.id)
            check(not op.dispatched,
                "direct op " .. op.seq .. " dispatched twice")
            check(op.terminal_count == 0,
                "direct op " .. op.seq .. " dispatched after terminal")
            op.dispatched = true
        end
        for _, cancellation in ipairs(events.cancellations) do
            local op = by_execution[cancellation.id]
            check(op ~= nil and op.kind == "direct",
                "cancellation for unknown execution " .. cancellation.id)
            check(op.terminal_count == 0,
                "cancellation after terminal for op " .. op.seq)
            direct_cancellations[cancellation.id] = true
        end
        for _, stream_event in ipairs(events.stream_events) do
            local op = by_execution[stream_event.id]
            check(op ~= nil and op.kind == "chat",
                "stream event for unknown execution " .. stream_event.id)
            op.stream_trace[#op.stream_trace + 1] =
                stream_event.type or stream_event.event.type
            if stream_event.event then
                local event = stream_event.event
                if event.type == "tool_call_requested" then
                    check(host_requests[stream_event.id] == nil,
                        "second host tool request for op " .. op.seq)
                    host_requests[stream_event.id] = event.id
                elseif event.type == "completed" then
                    op.stream_terminal_count = op.stream_terminal_count + 1
                    check(op.stream_terminal_count == 1, string.format(
                        "chat op %d (%s) completed twice, state=%s",
                        op.seq, op.behavior, tostring(op.state)))
                end
            else
                check(stream_event.type == "cancelled"
                    or stream_event.type == "timed_out"
                    or stream_event.type == "failed",
                    "unknown terminal stream event " .. tostring(stream_event.type))
                op.stream_terminal_count = op.stream_terminal_count + 1
                check(op.stream_terminal_count == 1, string.format(
                    "chat op %d (%s) got two terminal stream events, "
                        .. "second=%s state=%s",
                    op.seq, op.behavior, stream_event.type,
                    tostring(op.state) .. " trace=" .. table.concat(op.stream_trace, ",")))
            end
        end
        for _, completion in ipairs(events.completions) do
            local op = by_execution[completion.id]
            check(op ~= nil,
                "completion for unknown execution " .. completion.id)
            record_terminal(op, completion.state)
        end

        count = count + process_async_events()
        return count
    end

    local function process_events()
        -- A task started by the last scheduler batch of a poll can finish
        -- immediately, buffering its completion for the next poll. Drain
        -- until a full cycle at the same virtual instant is quiet; that
        -- is the "after draining" state the invariants describe.
        for _ = 1, 200 do
            if process_events_cycle() == 0 then
                break
            end
        end

        -- After draining both event channels the scheduler bookkeeping
        -- must match the driver bookkeeping exactly.
        local scheduler = runtime.scheduler
        check(scheduler.in_flight_count >= 0
            and scheduler.in_flight_count <= max_in_flight,
            "in_flight_count out of bounds: " .. scheduler.in_flight_count)
        check(scheduler.queued_count >= 0
            and scheduler.queued_count <= max_queued,
            "queued_count out of bounds: " .. scheduler.queued_count)
        if accepted - terminal
            ~= scheduler.in_flight_count + scheduler.queued_count then
            local live = {}
            for _, op in pairs(ops) do
                if op.accepted and op.terminal_count == 0 then
                    live[#live + 1] = string.format("%d:%s/%s exec=%s async=%s",
                        op.seq, op.kind, tostring(op.behavior),
                        tostring(op.execution_id), tostring(op.async_id))
                end
            end
            table.sort(live)
            local tasks = {}
            for id, task in pairs(scheduler.tasks) do
                tasks[#tasks + 1] = string.format("%d:%s/%s dl=%d",
                    id, task.provider, task.state, task.deadline_ms)
            end
            table.sort(tasks)
            error(string.format(
                "stress invariant violated: bookkeeping drift accepted=%d "
                    .. "terminal=%d in_flight=%d queued=%d now=%d live=[%s] "
                    .. "tasks=[%s] buffered_completions=%d",
                accepted, terminal, scheduler.in_flight_count,
                scheduler.queued_count, now_ms, table.concat(live, " "),
                table.concat(tasks, " "), #scheduler.completions))
        end
        local busy = {}
        for _, op in pairs(ops) do
            if op.kind == "chat" and op.accepted and op.terminal_count == 0 then
                check(not busy[op.aitheron_id],
                    "two live chats for aitheron " .. op.aitheron_id)
                busy[op.aitheron_id] = true
            end
        end
    end

    local next_seq = 0
    local function submit_op()
        next_seq = next_seq + 1
        local seq = next_seq
        local roll = rng:int(1, 100)
        local op = { seq = seq, terminal_count = 0, stream_terminal_count = 0, stream_trace = {} }
        ops[seq] = op
        local id, code
        if roll <= 40 then
            op.kind = "chat"
            op.behavior = rng:pick(CHAT_BEHAVIORS)
            op.aitheron_id = rng:pick(aitherons)
            id, code = runtime:submit_aitheron_chat_stream(
                op.aitheron_id,
                { role = "user", content = "op:" .. seq .. ":" .. op.behavior },
                { total_timeout = rng:int(50, 2000) / 1000 })
            op.execution_id = id
            if id then
                by_execution[id] = op
            end
        elseif roll <= 60 then
            op.kind = "async_tool"
            id, code = runtime:submit_async_tool({
                name = "stress_tool",
                arguments = { seq = seq },
                timeout_ms = rng:int(50, 2000)
            })
            op.async_id = id
            if id then
                by_async[id] = op
            end
        elseif roll <= 75 then
            op.kind = "async_storage"
            id, code = runtime:submit_async_storage({
                capability = rng:pick({ "session_store", "vector_store" }),
                operation = rng:pick({ "get", "put", "delete" }),
                arguments = { seq = seq },
                timeout_ms = rng:int(50, 2000)
            })
            op.async_id = id
            if id then
                by_async[id] = op
            end
        else
            op.kind = "direct"
            id, code = runtime:submit_execution(
                { seq = seq }, "direct", now_ms + rng:int(50, 2000))
            op.execution_id = id
            if id then
                by_execution[id] = op
            end
        end
        if id then
            op.accepted = true
            accepted = accepted + 1
        else
            check(code == "QUEUE_FULL" or code == "EVENT_BUFFER_FULL"
                or code == "AGENT_BUSY" or code == "TIMED_OUT",
                "unexpected rejection code " .. tostring(code))
            rejected[code] = (rejected[code] or 0) + 1
        end
    end

    local function live_ops(kind)
        local live = {}
        for _, op in pairs(ops) do
            if op.accepted and op.terminal_count == 0
                and (kind == nil or op.kind == kind) then
                live[#live + 1] = op
            end
        end
        table.sort(live, function(a, b) return a.seq < b.seq end)
        return live
    end

    local function random_live(kind)
        local live = live_ops(kind)
        if #live == 0 then
            return nil
        end
        return rng:pick(live)
    end

    local actions = {}
    actions[#actions + 1] = function() -- poll and drain events
        process_events()
    end
    actions[#actions + 1] = function() -- advance virtual time
        now_ms = now_ms + rng:int(1, 60)
    end
    actions[#actions + 1] = function() -- complete or fail an async op
        local op = random_live(rng:chance(50) and "async_tool" or "async_storage")
            or random_live("async_tool") or random_live("async_storage")
        if op then
            local failure = rng:chance(25) and "host boom" or nil
            -- Queued operations refuse completion with not_dispatched;
            -- that is part of the contract under test, not a failure.
            runtime:complete_async_tool(op.async_id,
                failure and nil or { seq = op.seq }, failure)
        end
    end
    actions[#actions + 1] = function() -- cancel a random live op
        local op = random_live()
        if not op then
            return
        end
        if op.kind == "async_tool" or op.kind == "async_storage" then
            runtime:cancel_async_tool(op.async_id)
        else
            runtime:cancel_execution(op.execution_id)
        end
    end
    actions[#actions + 1] = function() -- complete a dispatched direct op
        local candidates = {}
        for _, op in ipairs(live_ops("direct")) do
            if op.dispatched and not op.cancel_acknowledged
                and not op.completion_submitted then
                candidates[#candidates + 1] = op
            end
        end
        if #candidates > 0 then
            local op = rng:pick(candidates)
            local failure = rng:chance(25) and "direct boom" or nil
            local ok = pcall(function()
                runtime:complete_execution(op.execution_id,
                    failure and nil or { seq = op.seq }, failure)
            end)
            check(ok, "completing dispatched direct op " .. op.seq .. " raised")
            op.completion_submitted = true
        end
    end
    actions[#actions + 1] = function() -- acknowledge a direct cancellation
        local ids = {}
        for id in pairs(direct_cancellations) do
            ids[#ids + 1] = id
        end
        if #ids > 0 then
            table.sort(ids)
            local id = rng:pick(ids)
            direct_cancellations[id] = nil
            local op = by_execution[id]
            if rng:chance(50) then
                if op then
                    op.cancel_acknowledged = true
                end
                runtime:acknowledge_execution_cancel(id)
            else
                if op then
                    op.cancel_acknowledged = true
                end
                -- A late completion after cancellation must still produce
                -- exactly the one CANCELLED/TIMED_OUT terminal.
                pcall(function()
                    runtime:complete_execution(id, { late = true })
                end)
            end
        end
    end
    actions[#actions + 1] = function() -- deliver transport data or failure
        if pool then
            local ids = pool:pending_ids()
            if #ids > 0 then
                local id = rng:pick(ids)
                if rng:chance(75) then
                    pool:deliver(id, "data", "payload")
                else
                    pool:deliver(id, "failed")
                end
            end
        end
    end
    actions[#actions + 1] = function() -- answer a pending host tool request
        local ids = {}
        for id in pairs(host_requests) do
            ids[#ids + 1] = id
        end
        if #ids > 0 then
            table.sort(ids)
            local id = rng:pick(ids)
            local call_id = host_requests[id]
            host_requests[id] = nil
            local envelope
            if rng:chance(20) then
                envelope = {
                    ok = false,
                    error = { code = "host_failed", message = "host boom" }
                }
            else
                envelope = { ok = true, result = "host-result" }
            end
            local ok, err = pcall(function()
                return runtime:submit_execution_tool_result(id, call_id, envelope)
            end)
            if ok then
                host_results_accepted = host_results_accepted + 1
            else
                -- Cancellation or deadline expiry can win the race before
                -- the next poll; the terminal event still has to arrive
                -- exactly once, which process_events asserts.
                local message = tostring(err)
                check(message:find("not active", 1, true)
                    or message:find("no pending host tool", 1, true)
                    or message:find("timeout", 1, true),
                    "submit_execution_tool_result raised: " .. message)
            end
        end
    end

    local step_budget = op_total * 60 + 5000
    local steps = 0
    while next_seq < op_total or terminal < accepted do
        steps = steps + 1
        check(steps <= step_budget,
            "driver exceeded its step budget (possible deadlock): accepted="
                .. accepted .. " terminal=" .. terminal)
        if next_seq < op_total and (terminal >= accepted or rng:chance(45)) then
            submit_op()
        else
            rng:pick(actions)()
        end
        if steps % 7 == 0 then
            process_events()
        end
        -- Once every op is submitted, pushing virtual time past every
        -- deadline guarantees the drain terminates.
        if next_seq >= op_total and steps % 11 == 0 then
            now_ms = now_ms + 250
        end
    end
    process_events()

    check(terminal == accepted, "not every accepted op terminated")
    local scheduler = runtime.scheduler
    check(scheduler.in_flight_count == 0 and scheduler.queued_count == 0,
        "scheduler not drained")
    check(scheduler:is_idle(), "scheduler not idle after drain")
    check(next(scheduler.agent_tasks) == nil, "an aitheron is still busy")
    check(next(runtime.async_tasks) == nil, "async chat tasks leaked")
    check(next(runtime.async_agent_tasks) == nil, "async agent tasks leaked")
    check(next(runtime.aitherons.active_streams) == nil,
        "aitheron streams leaked")
    check(#runtime.async_tools:pending_list() == 0, "async ops leaked")
    if pool then
        check(#pool:pending_ids() == 0, "transport requests leaked")
        check(#pool.queued_events == 0, "transport events leaked")
    end
    for _, op in pairs(ops) do
        if op.accepted then
            check(op.terminal_count == 1,
                "op " .. op.seq .. " terminal count " .. op.terminal_count)
            if op.kind == "chat" then
                check(op.stream_terminal_count == 1, string.format(
                    "chat op %d (%s) stream terminal count %d state=%s trace=%s",
                    op.seq, op.behavior, op.stream_terminal_count,
                    tostring(op.state), table.concat(op.stream_trace, ",")))
            end
        else
            check(op.terminal_count == 0,
                "rejected op " .. op.seq .. " produced a terminal")
        end
    end
    check(#appends == expected_appends, string.format(
        "session store appends %d, expected %d succeeded chats",
        #appends, expected_appends))
    local seen_appends = {}
    for _, content in ipairs(appends) do
        check(not seen_appends[content],
            "duplicate session store append for " .. content)
        seen_appends[content] = true
    end
    for _, aitheron_id in ipairs(aitherons) do
        local history = runtime.aitherons.aitherons[aitheron_id].history
        check(#history == (succeeded_chats[aitheron_id] or 0), string.format(
            "aitheron %d history %d messages, expected %d",
            aitheron_id, #history, succeeded_chats[aitheron_id] or 0))
        -- Every aitheron must accept new work after the storm.
        local id = assert(runtime:submit_aitheron_chat_stream(
            aitheron_id,
            { role = "user", content = "op:" .. (100000 + aitheron_id) .. ":ok" },
            { total_timeout = 5 }))
        local done = false
        for _ = 1, 20 do
            local events = runtime:poll_executions()
            for _, completion in ipairs(events.completions) do
                if completion.id == id then
                    check(completion.state == "SUCCEEDED",
                        "post-stress chat did not succeed")
                    done = true
                end
            end
            if done then
                break
            end
        end
        check(done, "post-stress chat never completed")
    end

    runtime:stop({ mode = "cancel" })
    check(runtime:status() == "STOPPED", "runtime not stopped")
    if pool then
        check(pool.closed and pool.close_count == 1,
            "worker pool not closed exactly once")
    end

    local states = {}
    for _, op in pairs(ops) do
        if op.accepted then
            states[op.state] = (states[op.state] or 0) + 1
        end
    end
    print(string.format(
        "round %d seed=%d ops=%d accepted=%d succeeded=%d failed=%d "
            .. "cancelled=%d timed_out=%d rejected=%d steps=%d",
        round, seed, op_total, accepted, states.SUCCEEDED or 0,
        states.FAILED or 0, states.CANCELLED or 0, states.TIMED_OUT or 0,
        op_total - accepted, steps))
    return host_results_accepted
end

-- Shutdown with work in flight, in both modes. Every accepted execution
-- must still deliver exactly one terminal event: chat and direct
-- executions through the event drain, async operations through
-- poll_async_tools.
local function run_shutdown(mode)
    now_ms = 100000
    clock_auto_advance_ms = 0
    local stats = { provider_calls = {}, stream_closes = {} }
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 3,
        debug = false,
        timeout = 30,
        total_timeout = 30,
        chat_provider = new_provider(stats),
        tools = {
            allow = { "local_lookup", "host_lookup" },
            host = {
                {
                    name = "host_lookup",
                    input_schema = { type = "object" },
                    timeout_ms = 60000
                }
            }
        },
        concurrency = {
            max_in_flight = 3,
            max_queued = 8,
            max_pending_events = 4096
        }
    })
    runtime:register_tool({
        name = "local_lookup",
        input_schema = { type = "object" },
        handler = function()
            return "looked-up"
        end
    })
    runtime:start()
    local aitherons = {}
    for index = 1, 3 do
        aitherons[index] = runtime:create_aitheron({ name = "shutdown-" .. index })
    end

    local execution_ids = {}
    local async_ids = {}
    local seq = 0
    local function chat(aitheron_id, behavior)
        seq = seq + 1
        local id = assert(runtime:submit_aitheron_chat_stream(
            aitheron_id,
            { role = "user", content = "op:" .. seq .. ":" .. behavior },
            { total_timeout = 0.3 }))
        execution_ids[id] = true
        return id
    end
    chat(aitherons[1], "hang")
    chat(aitherons[2], "host_tool")
    chat(aitherons[3], "hang")
    local direct = assert(runtime:submit_execution(
        { seq = 900 }, "direct", now_ms + 300))
    execution_ids[direct] = true
    async_ids[assert(runtime:submit_async_tool({
        name = "stress_tool", timeout_ms = 300 }))] = true
    async_ids[assert(runtime:submit_async_storage({
        capability = "vector_store", operation = "put", timeout_ms = 300 }))] = true
    -- Queued work behind the in-flight limit.
    local queued_direct = assert(runtime:submit_execution(
        { seq = 901 }, "direct", now_ms + 300))
    execution_ids[queued_direct] = true
    async_ids[assert(runtime:submit_async_tool({
        name = "stress_tool", timeout_ms = 300 }))] = true

    runtime:poll_executions()
    local pool = pools[#pools]

    if mode == "drain" then
        -- Model real time passing while stop() polls: each clock read
        -- advances virtual time, so deadlines expire during the drain.
        clock_auto_advance_ms = 5
        runtime:stop({ mode = "drain", timeout = 2 })
        clock_auto_advance_ms = 0
    else
        runtime:stop({ mode = "cancel" })
    end
    check(runtime:status() == "STOPPED", mode .. " stop did not stop")
    check(runtime.scheduler:is_idle(), mode .. " stop left scheduler work")
    check(runtime.scheduler.in_flight_count == 0
        and runtime.scheduler.queued_count == 0,
        mode .. " stop left counts behind")
    check(next(runtime.async_tasks) == nil, mode .. " stop leaked chat tasks")
    check(pool.closed and pool.close_count == 1,
        mode .. " stop did not close the worker pool exactly once")
    check(#pool:pending_ids() == 0, mode .. " stop leaked transport requests")
    runtime:stop({ mode = mode }) -- idempotent

    local terminals = {}
    local stream_terminals = {}
    local events, dropped = runtime:poll_events()
    check(dropped == 0, mode .. " stop dropped shutdown events")
    for _, event in ipairs(events) do
        if event.state and execution_ids[event.id] then
            terminals[event.id] = (terminals[event.id] or 0) + 1
        elseif event.type and execution_ids[event.id] then
            stream_terminals[event.id] = (stream_terminals[event.id] or 0) + 1
        end
    end
    for id in pairs(execution_ids) do
        check(terminals[id] == 1, string.format(
            "%s stop delivered %s terminal events for execution %d",
            mode, tostring(terminals[id]), id))
    end
    local async_events = runtime:poll_async_tools()
    local async_terminals = {}
    for _, completion in ipairs(async_events.completions) do
        async_terminals[completion.id] = (async_terminals[completion.id] or 0) + 1
    end
    for _, cancellation in ipairs(async_events.cancellations) do
        async_terminals[cancellation.id] =
            (async_terminals[cancellation.id] or 0) + 1
    end
    for id in pairs(async_ids) do
        check(async_terminals[id] == 1, string.format(
            "%s stop delivered %s terminal events for async op %d",
            mode, tostring(async_terminals[id]), id))
    end
    check(#runtime.async_tools:pending_list() == 0,
        mode .. " stop leaked async ops")
    print("shutdown " .. mode .. " with work in flight passed")
end

local total_host_results = 0
for round = 1, rounds do
    total_host_results = total_host_results
        + run_round(round, base_seed + round - 1)
end
check(total_host_results > 0, "no host tool result was ever accepted")
run_shutdown("cancel")
run_shutdown("drain")

print("interleaved stress tests passed")
