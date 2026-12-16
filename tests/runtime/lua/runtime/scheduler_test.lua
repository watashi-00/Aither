local Scheduler = require("aither.core.scheduler")

local now_ms = 100
local function new_scheduler(options)
    options.clock = function()
        return now_ms
    end
    return Scheduler.new(options)
end

local function request(name)
    return { name = name }
end

local function new_fake_transport(latency_ms)
    return {
        latency_ms = latency_ms,
        pending = {},
        active_count = 0,
        peak_active_count = 0,
        accept = function(self, requests)
            for _, item in ipairs(requests) do
                self.pending[item.id] = {
                    due_ms = now_ms + self.latency_ms,
                    request = item
                }
                self.active_count = self.active_count + 1
                self.peak_active_count = math.max(
                    self.peak_active_count,
                    self.active_count
                )
            end
        end,
        advance = function(self, scheduler)
            local completed = {}
            for id, item in pairs(self.pending) do
                if item.due_ms <= now_ms then
                    completed[#completed + 1] = {
                        id = id,
                        request = item.request
                    }
                end
            end
            for _, item in ipairs(completed) do
                self.pending[item.id] = nil
                self.active_count = self.active_count - 1
                scheduler:complete(item.id, {
                    response = "response:" .. item.request.request.name
                })
            end
        end
    }
end

local scheduler = new_scheduler({
    max_in_flight = 2,
    max_queued = 2,
    provider_limits = { ollama = 1 }
})
local expired_submission, expired_reason = scheduler:submit(
    request("already-expired"),
    "ollama",
    now_ms,
    99
)
assert(expired_submission == nil and expired_reason == "TIMED_OUT")

local first = assert(scheduler:submit(request("first"), "ollama", 1000, 1))
local second = assert(scheduler:submit(request("second"), "ollama", 1000, 2))
local third = assert(scheduler:submit(request("third"), "other", 1000, 3))

local events = scheduler:poll()
assert(#events.requests == 2)
assert(events.requests[1].id == first)
assert(events.requests[1].request.name == "first")
assert(events.requests[2].id == third)
assert(scheduler.queued_count == 1)
assert(scheduler.in_flight_count == 2)

scheduler:complete(first, "first-result")
events = scheduler:poll()
assert(#events.completions == 1)
assert(events.completions[1].id == first)
assert(events.completions[1].state == "SUCCEEDED")
assert(events.completions[1].result == "first-result")
assert(#events.requests == 1)
assert(events.requests[1].id == second)

scheduler:complete(third, nil, "provider failed")
scheduler:complete(second, "second-result")
events = scheduler:poll()
assert(#events.completions == 2)
assert(events.completions[1].id == third)
assert(events.completions[1].state == "FAILED")
assert(events.completions[1].error == "provider failed")
assert(events.completions[2].id == second)
assert(events.completions[2].state == "SUCCEEDED")
assert(scheduler.queued_count == 0)
assert(scheduler.in_flight_count == 0)

local async_scheduler = new_scheduler({
    max_in_flight = 2,
    max_queued = 2
})
local fake_transport = new_fake_transport(10)
local async_ids = {}
for index = 1, 3 do
    async_ids[index] = assert(async_scheduler:submit(
        request("async-" .. index),
        "fake-provider",
        1000
    ))
end
events = async_scheduler:poll()
assert(#events.requests == 2)
fake_transport:accept(events.requests)
assert(fake_transport.peak_active_count == 2)

now_ms = 110
fake_transport:advance(async_scheduler)
events = async_scheduler:poll()
assert(#events.completions == 2)
assert(#events.requests == 1 and events.requests[1].id == async_ids[3])
fake_transport:accept(events.requests)
assert(fake_transport.peak_active_count == 2)

now_ms = 120
fake_transport:advance(async_scheduler)
events = async_scheduler:poll()
assert(#events.completions == 1)
assert(events.completions[1].id == async_ids[3])
assert(events.completions[1].result.response == "response:async-3")

local bounded = new_scheduler({
    max_in_flight = 1,
    max_queued = 1
})
local active = assert(bounded:submit(request("active"), "ollama", 1000, 10))
events = bounded:poll()
assert(#events.requests == 1)
local queued = assert(bounded:submit(request("queued"), "ollama", 1000, 11))
local rejected, rejection = bounded:submit(request("overflow"), "ollama", 1000, 12)
assert(rejected == nil and rejection == "QUEUE_FULL")
local busy, busy_reason = bounded:submit(request("duplicate"), "other", 1000, 10)
assert(busy == nil and busy_reason == "AGENT_BUSY")

assert(bounded:cancel(queued))
events = bounded:poll()
assert(#events.completions == 1)
assert(events.completions[1].id == queued)
assert(events.completions[1].state == "CANCELLED")

-- Agent tasks waiting on IO complete directly on cancel: Runtime-managed
-- streams cannot acknowledge a cancellation, so routing them through
-- CANCELLING would strand the task and its agent slot forever.
assert(bounded:cancel(active))
events = bounded:poll()
assert(#events.cancellations == 0)
assert(#events.completions == 1)
assert(events.completions[1].id == active)
assert(events.completions[1].state == "CANCELLED")
local late_ok = pcall(function()
    bounded:complete(active, "late-result")
end)
assert(not late_ok)

local deadlines = new_scheduler({
    max_in_flight = 1,
    max_queued = 1
})
local waiting = assert(deadlines:submit(request("waiting"), "ollama", 1000))
local expired_queued = assert(deadlines:submit(request("queued-timeout"), "ollama", 200))
events = deadlines:poll()
assert(#events.requests == 1 and events.requests[1].id == waiting)

now_ms = 200
events = deadlines:poll()
assert(#events.completions == 1)
assert(events.completions[1].id == expired_queued)
assert(events.completions[1].state == "TIMED_OUT")
assert(#events.cancellations == 0)

now_ms = 1000
deadlines:poll()
deadlines:acknowledge_cancel(waiting)
events = deadlines:poll()
assert(#events.completions == 1)
assert(events.completions[1].id == waiting)
assert(events.completions[1].state == "TIMED_OUT")
assert(#events.cancellations == 0)

local bounded_events = new_scheduler({
    max_in_flight = 1,
    max_queued = 0
})
local completed = assert(
    bounded_events:submit(request("event-buffer"), "ollama", 2000)
)
bounded_events:poll()
bounded_events:complete(completed, "done")
local buffered, buffer_reason = bounded_events:submit(
    request("buffer-full"),
    "ollama",
    2000
)
assert(buffered == nil and buffer_reason == "EVENT_BUFFER_FULL")
events = bounded_events:poll()
assert(#events.completions == 1)
local after_drain = assert(
    bounded_events:submit(request("after-drain"), "ollama", 2000)
)
assert(after_drain > completed)

local cancellation_load = new_scheduler({
    max_in_flight = 1,
    max_queued = 130
})
local active_execution = assert(
    cancellation_load:submit(request("load-active"), "provider-a", 2000)
)
local queued_executions = {}
for index = 1, 130 do
    queued_executions[index] = assert(cancellation_load:submit(
        request("load-queued-" .. index),
        "provider-a",
        2000
    ))
end
cancellation_load:poll()
for index = 1, 80 do
    assert(cancellation_load:cancel(queued_executions[index]))
end
events = cancellation_load:poll()
assert(#events.completions == 80)
cancellation_load:complete(active_execution, "active-finished")
events = cancellation_load:poll()
assert(#events.requests == 1)
assert(events.requests[1].id == queued_executions[81])

print("scheduler tests passed")
