local NativeTransport = require("aither.transport.native")

local listener = NativeTransport.listen_tcp("127.0.0.1", 0)
local port = listener:port()
assert(port > 0 and port <= 65535)
assert(listener:accept(1, 1000) == nil)

local pool = NativeTransport.new_worker_pool(1, 1, 8)
local request_id, submit_error = pool:submit(
    "127.0.0.1",
    port,
    "listener-test",
    1000,
    1000,
    1024
)
assert(request_id, submit_error)

local started_at = NativeTransport.monotonic_ms()
local channel
while channel == nil
    and NativeTransport.monotonic_ms() - started_at < 2000 do
    channel = listener:accept(50, 1000)
end
assert(channel, "timed out accepting a local test connection")
assert(channel:receive(64, 1000) == "listener-test")
channel:send("listener-response", 1000)
channel:close()

local received_response = false
local response_chunks = {}
started_at = NativeTransport.monotonic_ms()
while not received_response
    and NativeTransport.monotonic_ms() - started_at < 2000 do
    for _, event in ipairs(pool:poll()) do
        if event.id == request_id then
            if event.type == "data" then
                response_chunks[#response_chunks + 1] = event.data
            elseif event.type == "failed" then
                error("local test request failed: " .. tostring(event.error))
            elseif event.type == "completed" then
                received_response = true
            end
        end
    end
end
assert(received_response, "timed out waiting for the local test response")
assert(table.concat(response_chunks) == "listener-response")

pool:close()
listener:close()
print("native transport listener tests passed")
