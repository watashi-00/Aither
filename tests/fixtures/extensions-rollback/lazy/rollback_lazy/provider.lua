return {
    new = function(options)
        return {
            model = options.model,
            supports_worker_transport = true,
            chat = function(self)
                return {
                    message = {
                        role = "assistant",
                        content = "lazy provider works"
                    },
                    model = self.model
                }
            end,
            chat_stream = function()
                return {
                    next = function()
                        return nil
                    end,
                    close = function() end
                }
            end
        }
    end
}
