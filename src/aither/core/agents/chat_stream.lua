local AgentChatStream = {}

---@param manager AitheronManager
---@param id integer
---@param user_message AitherChatMessage
---@param source AitherChatStream
---@param defer_history_commit boolean?
---@param on_terminal fun(event: table)? Called once with the terminal
--- event (completed or stopped) of an agent run stream.
---@return AitherChatStream
function AgentChatStream.new(
    manager,
    id,
    user_message,
    source,
    defer_history_commit,
    on_terminal
)
    local stream = {
        manager = manager,
        agent_id = id,
        source = source,
        user_message = user_message,
        closed = false,
        completed = false,
        defer_history_commit = defer_history_commit == true,
        history_committed = false,
        stopped = false,
        on_terminal = on_terminal
    }

    function stream:commit_history()
        if self.stopped then
            error(
                "Cannot commit Aitheron history for a stopped agent run",
                2
            )
        end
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

    function stream:submit_tool_result(call_id, result)
        if self.closed or self.completed then
            error("Aitheron chat stream is not active", 2)
        end
        if type(self.source.submit_tool_result) ~= "function" then
            error("Aitheron chat stream does not have a pending host tool call", 2)
        end
        return self.source:submit_tool_result(call_id, result)
    end

    function stream:submit_tool_approval(call_id, decision)
        if self.closed or self.completed then
            error("Aitheron chat stream is not active", 2)
        end
        if type(self.source.submit_tool_approval) ~= "function" then
            error("Aitheron chat stream does not have a pending tool approval", 2)
        end
        return self.source:submit_tool_approval(call_id, decision)
    end

    function stream:tool_messages()
        if type(self.source.tool_messages) == "function" then
            return self.source:tool_messages()
        end
        return self.tool_messages or {}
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
            if self.on_terminal then
                self.on_terminal(event)
            end
            if not self.defer_history_commit then
                self:commit_history()
            end
        elseif event.type == "stopped" and not self.completed then
            -- A stopped agent run commits no history turn: the partial
            -- transcript stays available in the run result, and the
            -- Aitheron is free for the next turn.
            self.completed = true
            self.stopped = true
            if type(self.source.tool_messages) == "function" then
                self.tool_messages = self.source:tool_messages()
            else
                self.tool_messages = {}
            end
            if self.on_terminal then
                self.on_terminal(event)
            end
            self.manager.active_streams[self.agent_id] = nil
        end
        return event
    end

    return stream
end

return AgentChatStream
