return function()
    local runtime = { cancel_tokens = {} }

    function runtime:start()
        return true
    end

    function runtime:stop()
        return true
    end

    function runtime:echo(value)
        return value
    end

    function runtime:count(...)
        return select("#", ...)
    end

    function runtime:register_stream_cancel_token(token_id, token)
        self.cancel_tokens[token_id] = token
    end

    function runtime:unregister_stream_cancel_token(token_id)
        self.cancel_tokens[token_id] = nil
    end

    function runtime:open_chat_stream(_, options)
        self.stream_token_id = options._aither_cancel_token
        return 42
    end

    function runtime:next_chat_stream()
        return {
            type = "completed",
            response = {
                model = "test",
                message = { role = "assistant", content = "done" }
            }
        }
    end

    function runtime:close_chat_stream()
        assert(self.cancel_tokens[self.stream_token_id] ~= nil)
        self.stream_closed = true
    end

    return runtime
end
