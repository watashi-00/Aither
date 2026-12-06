local AgentChatStream = {}

---@param manager AitherAgentManager
---@param id integer
---@param agent AitherManagedAgent
---@param user_message AitherChatMessage
---@param source AitherChatStream
---@param copy_message fun(message: AitherChatMessage): AitherChatMessage
---@return AitherChatStream
function AgentChatStream.new(manager, id, agent, user_message, source, copy_message)
    local stream = {
        manager = manager,
        agent = agent,
        agent_id = id,
        source = source,
        user_message = user_message,
        copy_message = copy_message,
        closed = false,
        completed = false
    }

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
                    tostring(event) .. "; failed to close agent chat stream: "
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
            self.agent.history[#self.agent.history + 1] = self.user_message
            self.agent.history[#self.agent.history + 1] =
                self.copy_message(event.response.message)
            self.manager.active_streams[self.agent_id] = nil
        end
        return event
    end

    return stream
end

return AgentChatStream
