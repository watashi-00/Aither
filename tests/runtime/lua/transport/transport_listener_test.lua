local NativeTransport = require("aither.transport.native")

local listener = NativeTransport.listen_tcp("127.0.0.1", 0)
local port = listener:port()
assert(port > 0 and port <= 65535)
assert(listener:accept(1, 1000) == nil)

local direct_client = NativeTransport.open_tcp("127.0.0.1", port, 1000)
local direct_channel = listener:accept(1000, 1000)
assert(direct_channel, "timed out accepting a direct test connection")
local pending_data, pending_status = direct_channel:try_receive(64)
assert(pending_data == nil and pending_status == "pending")
direct_client:send("nonblocking-listener-test", 1000)
local direct_data
local direct_status
local direct_deadline = NativeTransport.monotonic_ms() + 2000
repeat
    direct_data, direct_status = direct_channel:try_receive(64)
until direct_data ~= nil
    or direct_status ~= "pending"
    or NativeTransport.monotonic_ms() >= direct_deadline
assert(direct_data == "nonblocking-listener-test", "nonblocking receive missed available data")
direct_channel:close()
direct_client:close()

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

local descriptor_holders = {}
for _ = 1, 1100 do
    local file = io.tmpfile()
    if not file then
        break
    end
    descriptor_holders[#descriptor_holders + 1] = file
end

if #descriptor_holders >= 1024 then
    local high_listener = NativeTransport.listen_tcp("127.0.0.1", 0)
    local high_port = high_listener:port()
    local high_pool = NativeTransport.new_worker_pool(1, 1, 8)
    local high_request_id, high_submit_error = high_pool:submit(
        "127.0.0.1",
        high_port,
        "high-descriptor-test",
        1000,
        1000,
        1024
    )
    assert(high_request_id, high_submit_error)

    started_at = NativeTransport.monotonic_ms()
    channel = nil
    while channel == nil
        and NativeTransport.monotonic_ms() - started_at < 2000 do
        channel = high_listener:accept(50, 1000)
    end
    assert(channel, "timed out accepting a high-descriptor connection")
    assert(channel:receive(64, 1000) == "high-descriptor-test")
    channel:send("high-descriptor-response", 1000)
    channel:close()

    received_response = false
    response_chunks = {}
    started_at = NativeTransport.monotonic_ms()
    while not received_response
        and NativeTransport.monotonic_ms() - started_at < 2000 do
        for _, event in ipairs(high_pool:poll()) do
            if event.id == high_request_id then
                if event.type == "data" then
                    response_chunks[#response_chunks + 1] = event.data
                elseif event.type == "failed" then
                    error("high-descriptor request failed: " .. tostring(event.error))
                elseif event.type == "completed" then
                    received_response = true
                end
            end
        end
    end
    assert(received_response, "timed out waiting for the high-descriptor response")
    assert(table.concat(response_chunks) == "high-descriptor-response")

    high_pool:close()
    high_listener:close()
end
for _, file in ipairs(descriptor_holders) do
    file:close()
end

print("native transport listener tests passed")
