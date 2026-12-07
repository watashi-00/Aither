local SSE = {}
local Parser = {}
Parser.__index = Parser

local function reset_event(self)
    self.event_name = nil
    self.data = {}
    self.has_data = false
end

local function dispatch_event(self)
    if not self.has_data then
        reset_event(self)
        return nil
    end

    local event = {
        type = self.event_name ~= nil and self.event_name ~= ""
            and self.event_name or "message",
        data = table.concat(self.data, "\n")
    }
    if self.last_event_id ~= nil then
        event.id = self.last_event_id
    end

    reset_event(self)
    return event
end

function Parser:next()
    while not self.finished do
        local line = self.read_line()
        if line == nil then
            self.finished = true
            reset_event(self)
            return nil
        end
        if type(line) ~= "string" then
            error("SSE read_line must return a string or nil", 2)
        end

        if line == "" then
            local event = dispatch_event(self)
            if event then
                return event
            end
        elseif line:sub(1, 1) ~= ":" then
            local separator = line:find(":", 1, true)
            local field = separator and line:sub(1, separator - 1) or line
            local value = separator and line:sub(separator + 1) or ""
            if value:sub(1, 1) == " " then
                value = value:sub(2)
            end

            if field == "data" then
                self.data[#self.data + 1] = value
                self.has_data = true
            elseif field == "event" then
                self.event_name = value
            elseif field == "id" and not value:find("\0", 1, true) then
                self.last_event_id = value
            end
        end
    end
    return nil
end

---@param read_line fun(): string|nil
---@return table
function SSE.new(read_line)
    if type(read_line) ~= "function" then
        error("SSE requires a read_line function", 2)
    end

    return setmetatable({
        read_line = read_line,
        data = {},
        has_data = false,
        finished = false
    }, Parser)
end

return SSE
