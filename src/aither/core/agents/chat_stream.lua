local AgentChatStream = {}

---@param manager AitheronManager
---@param id integer
---@param user_message AitherChatMessage
---@param source AitherChatStream
---@param defer_history_commit boolean?
---@return AitherChatStream
function AgentChatStream.new(
    manager,
    id,
    user_message,
    source,
    defer_history_commit
)
    local stream = {
        manager = manager,
        agent_id = id,
        source = source,
        user_message = user_message,
        closed = false,
        completed = false,
        defer_history_commit = defer_history_commit == true,
        history_committed = false
    }

    function stream:commit_history()
        if not self.completed then
            error("Cannot commit Aitheron history before stream completion", 2)
        end
        if self.history_committed then
            return false
        end

        local ok, err = pcall(function()
            self.manager:append_history_turn(
                self.agent_id,
                self.user_message,
                self.source_response.message,
                self.tool_messages or {}
            )
        end)
        if not ok then
            local close_ok, close_error = pcall(function()
                self:close()
            end)
            if not close_ok then
                error(
                    tostring(err) .. "; failed to close Aitheron chat stream: "
                        .. tostring(close_error),
                    0
                )
            end
            error(err, 0)
        end
        self.history_committed = true
        self.manager.active_streams[self.agent_id] = nil
        return true
    end

    function stream:close()
        if self.closed then
            return
        end
        self.closed = true
        self.manager.active_streams[self.agent_id] = nil
        self.source:close()
    end

    function stream:next()
        if self.closed then
            return nil
        end

        local ok, event = pcall(function()
            return self.source:next()
        end)
        if self.closed then
            return nil
        end
        if not ok then
            local close_ok, close_error = pcall(function()
                self:close()
            end)
            if not close_ok then
                error(
                    tostring(event) .. "; failed to close Aitheron chat stream: "
                        .. tostring(close_error),
                    0
                )
            end
            error(event, 0)
        end
        if event == nil then
            self:close()
            return nil
        end

        if event.type == "completed" and not self.completed then
            self.completed = true
            self.source_response = event.response
            if type(self.source.tool_messages) == "function" then
                self.tool_messages = self.source:tool_messages()
            else
                self.tool_messages = {}
            end
            if not self.defer_history_commit then
                self:commit_history()
            end
        end
        return event
    end

    return stream
end

return AgentChatStream
