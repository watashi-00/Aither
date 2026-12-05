---@class AitherProviderQueue
---@field ids (integer|false)[]
---@field head integer

---@class AitherProviderQueues
---@field limits table<string, integer>
---@field default_limit integer
---@field queues table<string, AitherProviderQueue>
---@field order string[]
---@field cursor integer
---@field active table<string, integer>
---@field queued table<string, integer>
---@field new fun(provider_limits: table<string, integer>, default_limit: integer): AitherProviderQueues
---@field can_start fun(self: AitherProviderQueues, provider: string): boolean
---@field enqueue fun(self: AitherProviderQueues, task: AitherSchedulerTask)
---@field remove_queued fun(self: AitherProviderQueues, task: AitherSchedulerTask, tasks: table<integer, AitherSchedulerTask>)
---@field admit fun(self: AitherProviderQueues, task: AitherSchedulerTask, tasks: table<integer, AitherSchedulerTask>)
---@field finish fun(self: AitherProviderQueues, provider: string, tasks: table<integer, AitherSchedulerTask>)
---@field next fun(self: AitherProviderQueues, tasks: table<integer, AitherSchedulerTask>): AitherSchedulerTask?
---@field clear fun(self: AitherProviderQueues)
local ProviderQueues = {}
ProviderQueues.__index = ProviderQueues

---@param self AitherProviderQueues
---@param provider string
local function remove_provider(self, provider)
    for index, value in ipairs(self.order) do
        if value == provider then
            table.remove(self.order, index)
            if self.cursor > index then
                self.cursor = self.cursor - 1
            end
            if self.cursor > #self.order then
                self.cursor = 1
            end
            break
        end
    end
    self.queues[provider] = nil
    self.active[provider] = nil
    self.queued[provider] = nil
end

---@param self AitherProviderQueues
---@param provider string
---@param tasks table<integer, AitherSchedulerTask>
local function prune(self, provider, tasks)
    local queue = self.queues[provider]
    if not queue then
        return
    end

    local queued = self.queued[provider] or 0
    if queued == 0 then
        queue.ids = {}
        queue.head = 1
    else
        local pending_slots = #queue.ids - queue.head + 1
        local stale_slots = pending_slots - queued
        if stale_slots >= 64 and stale_slots >= queued then
            local remaining = {}
            for index = queue.head, #queue.ids do
                local id = queue.ids[index]
                local task
                if id then
                    task = tasks[id]
                end
                if task and task.state == "QUEUED" then
                    remaining[#remaining + 1] = id
                    task.queue_index = #remaining
                end
            end
            queue.ids = remaining
            queue.head = 1
        end
    end

    if queued == 0 and (self.active[provider] or 0) == 0 then
        remove_provider(self, provider)
    end
end

---@param provider_limits table<string, integer>
---@param default_limit integer
---@return AitherProviderQueues
function ProviderQueues.new(provider_limits, default_limit)
    return setmetatable({
        limits = provider_limits,
        default_limit = default_limit,
        queues = {},
        order = {},
        cursor = 1,
        active = {},
        queued = {}
    }, ProviderQueues)
end

---@param provider string
---@return boolean
function ProviderQueues:can_start(provider)
    local limit = self.limits[provider] or self.default_limit
    return (self.active[provider] or 0) < limit
end

---@param task AitherSchedulerTask
function ProviderQueues:enqueue(task)
    local queue = self.queues[task.provider]
    if not queue then
        queue = { ids = {}, head = 1 }
        self.queues[task.provider] = queue
        self.order[#self.order + 1] = task.provider
    end
    queue.ids[#queue.ids + 1] = task.id
    task.queue_index = #queue.ids
    self.queued[task.provider] = (self.queued[task.provider] or 0) + 1
end

---@param task AitherSchedulerTask
---@param tasks table<integer, AitherSchedulerTask>
function ProviderQueues:remove_queued(task, tasks)
    if task.queue_index == nil then
        return
    end
    local queue = self.queues[task.provider]
    if queue then
        queue.ids[task.queue_index] = false
    end
    task.queue_index = nil
    self.queued[task.provider] = self.queued[task.provider] - 1
    prune(self, task.provider, tasks)
end

---@param task AitherSchedulerTask
---@param tasks table<integer, AitherSchedulerTask>
function ProviderQueues:admit(task, tasks)
    if task.queue_index == nil then
        error("execution is not in a provider queue", 2)
    end
    local queue = self.queues[task.provider]
    queue.ids[task.queue_index] = false
    task.queue_index = nil
    self.queued[task.provider] = self.queued[task.provider] - 1
    self.active[task.provider] = (self.active[task.provider] or 0) + 1
    prune(self, task.provider, tasks)
end

---@param provider string
---@param tasks table<integer, AitherSchedulerTask>
function ProviderQueues:finish(provider, tasks)
    self.active[provider] = self.active[provider] - 1
    prune(self, provider, tasks)
end

---@param tasks table<integer, AitherSchedulerTask>
---@return AitherSchedulerTask?
function ProviderQueues:next(tasks)
    local attempts = #self.order
    while attempts > 0 and #self.order > 0 do
        if self.cursor > #self.order then
            self.cursor = 1
        end

        local provider = self.order[self.cursor]
        self.cursor = self.cursor + 1
        attempts = attempts - 1

        if self:can_start(provider) then
            local queue = self.queues[provider]
            while queue and queue.head <= #queue.ids do
                local id = queue.ids[queue.head]
                queue.ids[queue.head] = false
                queue.head = queue.head + 1
                local task
                if id then
                    task = tasks[id]
                end
                if task and task.state == "QUEUED" then
                    return task
                end
            end
            prune(self, provider, tasks)
        end
    end
    return nil
end

function ProviderQueues:clear()
    self.queues = {}
    self.order = {}
    self.cursor = 1
    self.active = {}
    self.queued = {}
end

return ProviderQueues
