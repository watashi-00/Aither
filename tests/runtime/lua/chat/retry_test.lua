package.path = "src/?.lua;src/?/init.lua;" .. package.path

local ProviderHTTP = require("aither.providers.commons.provider_http")
local Errors = require("aither.errors")
local JSON = require("aither.codecs.json")

local passed = 0
local failed = 0

local function assert(condition, message)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. tostring(message))
    end
end

local function assert_error(fn, message)
    local ok, err = pcall(fn)
    if not ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: expected error but none was raised: " .. tostring(message))
    end
end

-- Build a mock transport with controllable monotonic clock and sleep.
local function build_transport()
    local base = 0
    local sleeps = {}
    local transport = {
        monotonic_ms = function() return base end,
        sleep_ms = function(ms)
            sleeps[#sleeps + 1] = ms
            base = base + ms
        end,
        open_tcp = function() end,
        open_tls = function() end,
        supports_cancellation = false,
    }
    return transport, function() return sleeps end, function() return base end
end

-- Build a callback that fails N times then succeeds.
local function failing_callback(fail_count, fail_error, succeed_value)
    local calls = 0
    return function()
        calls = calls + 1
        if calls <= fail_count then
            error(fail_error, 0)
        end
        return succeed_value
    end
end

-- Test 1: No retry needed (first attempt succeeds)
do
    local transport, get_sleeps = build_transport()
    local result, attempt = ProviderHTTP._execute_with_retry(
        failing_callback(0, nil, { status = 200 }),
        { transport = transport },
        { total_timeout = 30, timeout = 10 },
        "TestProvider"
    )
    assert(attempt == 1, "single attempt when no failure")
    assert(result.status == 200, "successful result returned")
end

-- Test 2: 429-then-success with max_attempts=3
do
    local transport, get_sleeps = build_transport()
    local err_429 = Errors.new("upstream_http", {
        provider = "Test", status = 429, message = "rate limited",
        retryable = true, retry_after = 2
    })
    local result, attempt = ProviderHTTP._execute_with_retry(
        failing_callback(1, err_429, { status = 200 }),
        { transport = transport },
        { retry_max_attempts = 3, total_timeout = 30, timeout = 10 },
        "TestProvider"
    )
    assert(attempt == 2, "retried once after 429")
    assert(#get_sleeps() == 1, "slept once")
    assert(get_sleeps()[1] == 2000, "honored Retry-After: 2s -> 2000ms")
end

-- Test 3: 503-then-success with exponential backoff (no Retry-After)
do
    local transport, get_sleeps = build_transport()
    local err_503 = Errors.new("upstream_http", {
        provider = "Test", status = 503, message = "service unavailable",
        retryable = true
    })
    local result, attempt = ProviderHTTP._execute_with_retry(
        failing_callback(2, err_503, { status = 200 }),
        { transport = transport },
        { retry_max_attempts = 5, retry_base_delay = 1, retry_max_delay = 30,
          total_timeout = 30, timeout = 10 },
        "TestProvider"
    )
    assert(attempt == 3, "retried twice after 503")
    assert(#get_sleeps() == 2, "slept twice")
    -- First retry: base_delay * 2^0 = 1000ms
    -- Second retry: base_delay * 2^1 = 2000ms
    assert(get_sleeps()[1] == 1000, "first backoff 1000ms")
    assert(get_sleeps()[2] == 2000, "second backoff 2000ms")
end

-- Test 4: Non-retryable error is not retried
do
    local transport, get_sleeps = build_transport()
    local err_400 = Errors.new("upstream_http", {
        provider = "Test", status = 400, message = "bad request",
        retryable = false
    })
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            failing_callback(1, err_400, nil),
            { transport = transport },
            { retry_max_attempts = 5, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "non-retryable error is not retried")
    assert(#get_sleeps() == 0, "no sleep for non-retryable error")
end

-- Test 5: Max attempts exhausted
do
    local transport, get_sleeps = build_transport()
    local err_503 = Errors.new("upstream_http", {
        provider = "Test", status = 503, message = "service unavailable",
        retryable = true
    })
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            failing_callback(5, err_503, nil),
            { transport = transport },
            { retry_max_attempts = 3, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "error after max attempts exhausted")
    assert(#get_sleeps() == 2, "slept between attempts (3 attempts = 2 sleeps)")
end

-- Test 6: Deadline exhaustion stops retry
do
    local transport, get_sleeps = build_transport()
    -- Set monotonic clock close to deadline so no retry can happen
    transport.monotonic_ms = function() return 29000 end -- near 30s deadline
    local err_503 = Errors.new("upstream_http", {
        provider = "Test", status = 503, message = "service unavailable",
        retryable = true
    })
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            failing_callback(5, err_503, nil),
            { transport = transport },
            { retry_max_attempts = 5, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "error when deadline exhausted")
end

-- Test 7: Invalid retry_max_attempts
do
    local transport = build_transport()
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            function() return {} end,
            { transport = transport },
            { retry_max_attempts = 0, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "retry_max_attempts=0 is invalid")
end

-- Test 8: Invalid retry_base_delay
do
    local transport = build_transport()
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            function() return {} end,
            { transport = transport },
            { retry_base_delay = -1, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "negative retry_base_delay is invalid")
end

-- Test 9: Jitter scales exponential backoff deterministically when a random
-- source is injected; Retry-After remains exact and is covered above.
do
    local transport, get_sleeps = build_transport()
    local err_503 = Errors.new("upstream_http", {
        provider = "Test", status = 503, message = "service unavailable",
        retryable = true
    })
    local samples = { 0, 1 }
    local result, attempt = ProviderHTTP._execute_with_retry(
        failing_callback(2, err_503, { status = 200 }),
        { transport = transport },
        {
            retry_max_attempts = 3,
            retry_base_delay = 1,
            retry_max_delay = 30,
            retry_jitter = 0.5,
            _aither_retry_random = function()
                return table.remove(samples, 1)
            end,
            total_timeout = 30,
            timeout = 10
        },
        "TestProvider"
    )
    assert(attempt == 3, "jittered retry succeeds on third attempt")
    assert(result.status == 200, "jittered retry returns success")
    assert(get_sleeps()[1] == 500, "jitter lower bound is 500ms")
    assert(get_sleeps()[2] == 3000, "jitter upper bound is 3000ms")
end

-- Test 10: Invalid retry_jitter
do
    local transport = build_transport()
    assert_error(function()
        ProviderHTTP._execute_with_retry(
            function() return {} end,
            { transport = transport },
            { retry_jitter = 1.1, total_timeout = 30, timeout = 10 },
            "TestProvider"
        )
    end, "retry_jitter above 1 is invalid")
end

print(string.format("Results: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
