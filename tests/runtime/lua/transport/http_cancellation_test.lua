local Cancellation = require("aither.transport.cancellation")
local Errors = require("aither.errors")
local HTTP = require("aither.protocols.http")
local ProviderHTTP = require("aither.providers.commons.provider_http")

-- A non-streaming HTTP request must forward the caller's cancellation
-- token to the transport channel, exactly like a streaming one;
-- dropping it left in-flight provider calls running after cancel.
do
    local captured_token
    local transport = {
        supports_cancellation = true,
        monotonic_ms = function() return 0 end,
        open_tcp = function(_, _, _, _, cancel_token)
            captured_token = cancel_token
            local sent = false
            return {
                send = function() end,
                receive = function()
                    if sent then
                        return nil
                    end
                    sent = true
                    return "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"
                end,
                close = function() end
            }
        end
    }
    local response = HTTP.request(
        transport,
        "http://127.0.0.1:8080/v1/chat",
        "POST",
        {},
        "{}",
        { timeout_ms = 1000, total_timeout_ms = 1000, cancel_token = 42 }
    )
    assert(response.status == 200)
    assert(captured_token == 42,
        "HTTP.request dropped the cancellation token")
end

-- A transport that cannot honor cancellation must fail explicitly
-- instead of silently running the request to completion.
do
    local opened = false
    local transport = {
        monotonic_ms = function() return 0 end,
        open_tcp = function()
            opened = true
            error("must not open")
        end
    }
    local ok, err = pcall(HTTP.request, transport,
        "http://127.0.0.1:8080/v1/chat", "POST", {}, "{}",
        { timeout_ms = 1000, total_timeout_ms = 1000, cancel_token = 42 })
    assert(not ok)
    assert(tostring(err):find("does not support cancellation", 1, true))
    assert(not opened)
end

-- An unregistered token belongs to an operation that already ended:
-- retry loops must stop instead of starting another attempt.
do
    assert(Cancellation.is_cancelled({ _aither_cancel_token = 987654321 }))
    assert(not Cancellation.is_cancelled({}))
    assert(not Cancellation.is_cancelled(nil))

    local slept = false
    local ok, err = pcall(Cancellation.sleep,
        { _aither_cancel_token = 987654321 }, "test-provider", 1000,
        function() slept = true end)
    assert(not ok)
    assert(Errors.is(err, "cancelled"))
    assert(err.retryable == false)
    assert(not slept)

    local attempts = 0
    local retry_ok, retry_err = pcall(ProviderHTTP.execute_with_retry,
        function()
            attempts = attempts + 1
            error(Errors.new("upstream_http", {
                message = "unavailable",
                status = 503,
                retryable = true
            }), 0)
        end,
        { transport = { monotonic_ms = function() return 0 end } },
        {
            _aither_cancel_token = 987654321,
            retry_max_attempts = 3,
            retry_base_delay = 0.001,
            retry_max_delay = 0.001,
            retry_jitter = 0,
            timeout = 5,
            total_timeout = 5
        },
        "test-provider")
    assert(not retry_ok)
    assert(Errors.is(retry_err, "cancelled"))
    assert(attempts == 0, "cancelled call started a provider attempt")
end

-- A native build without the cancellation check must fail explicitly
-- when a token is present, instead of reporting not cancelled and
-- letting retry backoff sleep through to another attempt.
do
    local original_native = package.loaded["aither.transport.native"]
    package.loaded["aither.transport.native"] = {}
    local ok, err = pcall(Cancellation.is_cancelled,
        { _aither_cancel_token = 42 })
    package.loaded["aither.transport.native"] = original_native
    assert(not ok)
    assert(tostring(err):find(
        "does not support cancellation checks", 1, true))
end

print("http cancellation tests passed")
