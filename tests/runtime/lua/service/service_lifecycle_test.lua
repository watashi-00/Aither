local NativeTransport = require("aither.transport.native")
local Service = require("aither.service.main")

local original_install_shutdown_handlers = NativeTransport.install_shutdown_handlers
local original_shutdown_requested = NativeTransport.shutdown_requested
NativeTransport.install_shutdown_handlers = function()
    return true
end
NativeTransport.shutdown_requested = function()
    return true
end

local ok, err = pcall(function()
    Service.run({
        deployment = "VM",
        host = "127.0.0.1",
        port = 0,
        runtime = {
            debug = false,
            timeout = 1,
            embedding = {
                provider = "ollama",
                model = "service-extension-embedding"
            },
            chat = {
                provider = "example.extension-chat",
                model = "service-extension-chat"
            }
        },
        extensions = {
            sources = {
                {
                    type = "local",
                    path = "tests/fixtures/provider-extensions"
                }
            }
        }
    })
end)

NativeTransport.install_shutdown_handlers = original_install_shutdown_handlers
NativeTransport.shutdown_requested = original_shutdown_requested

assert(ok, tostring(err))
print("Service extension lifecycle tests passed")
