return {
    initialize = function(runtime)
        runtime:register_provider("example.extension-chat", {
            new = function(options)
                return {
                    model = options.model,
                    supports_worker_transport = true,
                    chat = function(self)
                        return {
                            message = {
                                role = "assistant",
                                content = "extension provider works"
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
        })
        runtime:register_provider("example.extension-embedding", {
            new = function(options)
                return {
                    embed = function(_, input)
                        return {
                            vector = { #input, 0.5 },
                            model = options.model
                        }
                    end
                }
            end
        }, "embedding")
        runtime:register_provider("example.extension-vector-store", {
            new = function()
                return {
                    upsert = function() return true end,
                    search = function() return {} end
                }
            end
        }, "vector_store")
        runtime:register_provider("example.extension-session-store", {
            new = function()
                return {
                    load = function() return {} end,
                    append_turn = function() return true end,
                    clear = function() return true end,
                    delete = function() return true end
                }
            end
        }, "session_store")
        return {}
    end
}
