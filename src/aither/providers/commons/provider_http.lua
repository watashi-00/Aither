local HTTP = require("aither.protocols.http")
local Cancellation = require("aither.transport.cancellation")
local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")

local ProviderHTTP = {}

local function is_loopback_http_url(url)
    local authority = url:match("^http://([^/%?#]+)")
    if not authority or authority:find("@", 1, true) then
        return false
    end

    local host
    if authority:sub(1, 1) == "[" then
        host = authority:match("^%[([^%]]+)%]")
    else
        host = authority:match("^([^:]+)")
    end

    host = host and host:lower() or ""
    return host == "localhost" or host == "127.0.0.1" or host == "::1"
end

function ProviderHTTP.configure(options, provider_name, settings)
    settings = settings or {}
    if type(options) ~= "table" then
        error(provider_name .. " options must be a table", 3)
    end
    if not Validation.is_non_empty_string(options.model) then
        error(provider_name .. " requires a non-empty model", 3)
    end

    local base_url = options.base_url
    if base_url == nil then
        base_url = settings.default_base_url
    end
    if type(base_url) ~= "string"
        or not base_url:match("^https?://[^%s]+$")
        or base_url:find("[?#]") then
        error(provider_name .. " base_url must be an HTTP or HTTPS API URL", 3)
    end
    local authority = base_url:match("^https?://([^/]+)")
    if not authority or authority:find("@", 1, true) then
        error(provider_name .. " base_url must not contain URL credentials", 3)
    end
    local api_key = options.api_key
    if api_key ~= nil and (not Validation.is_non_empty_string(api_key)
        or api_key:find("[\r\n]")) then
        error(provider_name .. " api_key must be a non-empty single-line string", 3)
    end
    if base_url:match("^http://") and not is_loopback_http_url(base_url) then
        if settings.require_https ~= false then
            error(provider_name .. " base_url must use HTTPS unless it is loopback", 3)
        end
        if api_key then
            error(provider_name .. " api_key requires HTTPS unless the base_url is loopback", 3)
        end
    end

    local transport = options.transport
    if transport == nil then
        transport = require("aither.transport.native")
    end
    if type(transport) ~= "table" then
        error(provider_name .. " requires a transport module", 3)
    end

    if options.max_response_bytes ~= nil
        and not Validation.is_positive_integer(options.max_response_bytes) then
        error(provider_name .. " max_response_bytes must be a positive integer", 3)
    end

    local headers = {}
    for name, value in pairs(settings.headers or {}) do
        headers[name] = value
    end
    if api_key then
        headers[settings.api_key_header or "Authorization"] =
            (settings.api_key_prefix or "Bearer ") .. api_key
    end

    return {
        model = options.model,
        base_url = base_url:gsub("/+$", ""),
        api_key = api_key,
        headers = headers,
        transport = transport,
        max_response_bytes = options.max_response_bytes
    }
end

local function timeout_to_milliseconds(timeout, provider_name)
    if timeout == nil then
        return 5000
    end
    if not Validation.is_finite_positive_number(timeout) then
        error(provider_name .. " timeout must be a finite positive number", 3)
    end

    local timeout_ms = math.ceil(timeout * 1000)
    if timeout_ms > 4294967295 then
        error(provider_name .. " timeout exceeds the transport limit", 3)
    end
    return timeout_ms
end

local function request_options(config, options, provider_name, response_limit)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end

    return {
        timeout_ms = timeout_to_milliseconds(options.timeout, provider_name),
        total_timeout_ms = timeout_to_milliseconds(
            options.total_timeout or options.timeout,
            provider_name
        ),
        cancel_token = options._aither_cancel_token,
        max_response_bytes = response_limit or config.max_response_bytes
    }
end

local function headers_for(config, has_body)
    local headers = {}
    for name, value in pairs(config.headers or {}) do
        headers[name] = value
    end
    if has_body then
        headers["Content-Type"] = "application/json"
    end
    return headers
end

local function error_detail(body)
    local ok, decoded = pcall(JSON.decode, body)
    if not ok or type(decoded) ~= "table" then
        return nil
    end

    local detail = decoded.error
    if type(detail) == "table" then
        detail = detail.message
    end
    if type(detail) ~= "string" then
        detail = decoded.message
    end
    if type(detail) == "string" and detail ~= "" then
        return ": " .. detail
    end
    return nil
end

local function transport_failure(provider_name, cause)
    if Errors.is(cause) then
        return cause
    end
    local message = tostring(cause)
    local normalized = message:lower()
    local is_busy = normalized:find("queue_full", 1, true) ~= nil
        or normalized:find("worker pool is full", 1, true) ~= nil
    local is_timeout = normalized:find("timeout", 1, true) ~= nil
        or normalized:find("timed out", 1, true) ~= nil
        or normalized:find("deadline", 1, true) ~= nil
    local is_cancelled = normalized:find("cancelled", 1, true) ~= nil
        or normalized:find("canceled", 1, true) ~= nil
    local kind = "transport"
    if is_timeout then
        kind = "timeout"
    end
    if is_busy then
        kind = "busy"
    end
    if is_cancelled then
        kind = "cancelled"
    end
    return Errors.new(kind, {
        provider = provider_name,
        message = message,
        -- Cancellation is a caller decision; retrying or falling back
        -- after it spends money the caller just refused to spend.
        retryable = not is_cancelled
    })
end

local function retryable_error(err)
    return Errors.is(err) and err.retryable == true
end

local function retry_after_seconds(err)
    if type(err.retry_after) == "number" and err.retry_after > 0 then
        return err.retry_after
    end
    return nil
end

local function sleep_ms(transport, milliseconds)
    if milliseconds <= 0 then
        return
    end
    -- Real sleep through the native transport; spinning here burned a
    -- full core for the whole backoff and stalled async schedulers.
    local ok, native = pcall(require, "aither.transport.native")
    if ok and type(native.sleep_ms) == "function" then
        native.sleep_ms(milliseconds)
        return
    end
    if type(transport.monotonic_ms) ~= "function" then
        return
    end
    local deadline = transport.monotonic_ms() + milliseconds
    while transport.monotonic_ms() < deadline do
    end
end

local function transport_of(config)
    return config and config.transport
end

local function transport_monotonic_ms(transport)
    if transport and type(transport.monotonic_ms) == "function" then
        return transport.monotonic_ms()
    end
    return require("aither.transport.native").monotonic_ms()
end

local function execute_with_retry(fn, config, options, provider_name, on_retry)
    local max_attempts = 1
    if options.retry_max_attempts ~= nil then
        if not Validation.is_positive_integer(options.retry_max_attempts) then
            error(provider_name .. " retry_max_attempts must be a positive integer", 3)
        end
        max_attempts = options.retry_max_attempts
    end
    local base_delay_ms = 1000
    if options.retry_base_delay ~= nil then
        if not Validation.is_finite_positive_number(options.retry_base_delay) then
            error(provider_name .. " retry_base_delay must be a finite positive number", 3)
        end
        base_delay_ms = options.retry_base_delay * 1000
    end
    local max_delay_ms = 30000
    if options.retry_max_delay ~= nil then
        if not Validation.is_finite_positive_number(options.retry_max_delay) then
            error(provider_name .. " retry_max_delay must be a finite positive number", 3)
        end
        max_delay_ms = options.retry_max_delay * 1000
    end
    if max_delay_ms < base_delay_ms then
        error(provider_name .. " retry_max_delay must be no less than retry_base_delay", 3)
    end
    local jitter = 0
    if options.retry_jitter ~= nil then
        if not Validation.is_finite_number(options.retry_jitter)
            or options.retry_jitter < 0
            or options.retry_jitter > 1 then
            error(provider_name .. " retry_jitter must be a number from 0 to 1", 3)
        end
        jitter = options.retry_jitter
    end

    local total_timeout_ms = timeout_to_milliseconds(
        options.total_timeout or options.timeout,
        provider_name
    )
    local started_at_ms = transport_monotonic_ms(transport_of(config))
    local deadline_ms = started_at_ms + total_timeout_ms

    local attempt = 0
    local last_error = nil
    while true do
        -- A caller that cancelled during the previous attempt or its
        -- backoff must not start another attempt.
        Cancellation.check(options, provider_name)
        if attempt >= 1
            and transport_monotonic_ms(transport_of(config))
                >= deadline_ms then
            error(Cancellation.timeout_error(provider_name), 0)
        end
        attempt = attempt + 1
        local ok, result = pcall(fn)
        if ok then
            if Cancellation.is_cancelled(options) then
                if type(result) == "table"
                    and type(result.close) == "function" then
                    pcall(function()
                        result:close()
                    end)
                end
                error(Cancellation.error(provider_name), 0)
            end
            if transport_monotonic_ms(transport_of(config))
                >= deadline_ms then
                if type(result) == "table"
                    and type(result.close) == "function" then
                    pcall(function()
                        result:close()
                    end)
                end
                error(Cancellation.timeout_error(provider_name), 0)
            end
            return result, attempt
        end
        last_error = result
        if not retryable_error(last_error) then
            error(last_error, 0)
        end
        if attempt >= max_attempts then
            error(last_error, 0)
        end
        local now = transport_monotonic_ms(transport_of(config))
        if now >= deadline_ms then
            error(last_error, 0)
        end

        local delay_ms = base_delay_ms
        local ra = retry_after_seconds(last_error)
        if ra then
            delay_ms = ra * 1000
        else
            delay_ms = base_delay_ms * (2 ^ (attempt - 1))
            if jitter > 0 then
                local random = options._aither_retry_random or math.random
                local sample = random()
                if not Validation.is_finite_number(sample)
                    or sample < 0
                    or sample > 1 then
                    error(
                        provider_name
                            .. " retry random source must return a number from 0 to 1",
                        3
                    )
                end
                delay_ms = delay_ms
                    * (1 - jitter + 2 * jitter * sample)
            end
        end
        delay_ms = math.floor(delay_ms)
        if delay_ms > max_delay_ms then
            delay_ms = max_delay_ms
        end
        local remaining_ms = deadline_ms - now
        if remaining_ms <= 0 then
            error(last_error, 0)
        end
        if delay_ms > remaining_ms then
            delay_ms = remaining_ms
        end
        local transport = transport_of(config)
        Cancellation.sleep(options, provider_name, delay_ms, function(slice_ms)
            if transport and type(transport.sleep_ms) == "function" then
                transport.sleep_ms(slice_ms)
            else
                sleep_ms(transport, slice_ms)
            end
        end)
        if type(on_retry) == "function" then
            local ok_cb, err_cb = pcall(on_retry, attempt, delay_ms, last_error)
            if not ok_cb then
                -- on_retry failures never break the retry loop.
            end
        end
    end
end

local function call_transport(provider_name, callback)
    local ok, response = pcall(callback)
    if not ok then
        error(transport_failure(provider_name, response), 0)
    end
    return response
end

local function decode_json_response(status, body, provider_name, headers)
    local decoded_ok, decoded_body = pcall(JSON.decode, body)
    if status < 200 or status >= 300 then
        local fields = {
            provider = provider_name,
            status = status,
            message = provider_name .. " API returned HTTP " .. status
                .. (error_detail(body) or ""),
            retryable = status >= 500 or status == 429
        }
        if headers and type(headers) == "table" then
            local retry_after = headers["Retry-After"] or headers["retry-after"]
            if retry_after then
                local seconds = tonumber(retry_after)
                if seconds and seconds > 0 then
                    fields.retry_after = seconds
                end
            end
        end
        -- Credential and rate-limit failures carry their registry
        -- codes so hosts branch on category (fix credentials, back
        -- off) instead of parsing the HTTP status out of a message.
        -- Other statuses keep the legacy upstream_http kind, which
        -- the SDKs resolve to upstream_error.
        local kind = "upstream_http"
        if status == 401 or status == 403 then
            kind = "provider_auth_failed"
        elseif status == 429 then
            kind = "rate_limited"
        end
        error(Errors.new(kind, fields), 3)
    end
    if not decoded_ok then
        error(provider_name .. " API returned invalid JSON: " .. tostring(decoded_body), 3)
    end
    if type(decoded_body) ~= "table" then
        error(provider_name .. " API returned an invalid JSON object", 3)
    end

    return decoded_body
end

local function read_and_close(response, provider_name)
    local body_ok, body = pcall(function()
        return response:read_all()
    end)
    local close_ok, close_error = pcall(function()
        response:close()
    end)
    if not body_ok then
        local failure = transport_failure(provider_name, body)
        if not close_ok then
            failure.message = tostring(failure) .. "; failed to close HTTP response: "
                .. tostring(close_error)
        end
        error(failure, 3)
    end
    if not close_ok then
        error(transport_failure(provider_name, close_error), 3)
    end
    return body
end

local function stream_response(response, provider_name)
    return {
        status = response.status,
        read_line = function(_, ...)
            local ok, line, read_status = pcall(response.read_line, response, ...)
            if not ok then
                error(transport_failure(provider_name, line), 0)
            end
            return line, read_status
        end,
        close = function(_, ...)
            local ok, result = pcall(response.close, response, ...)
            if not ok then
                error(transport_failure(provider_name, result), 0)
            end
            return result
        end
    }
end

function ProviderHTTP.request_json(config, method, path, payload, options, provider_name)
    options = options or {}
    local body = payload and JSON.encode(payload) or ""
    local http_options = request_options(config, options, provider_name)
    local response, attempt = execute_with_retry(function()
        return call_transport(provider_name, function()
            return HTTP.request(
                config.transport,
                config.base_url .. path,
                method,
                headers_for(config, payload ~= nil),
                body,
                http_options
            )
        end)
    end, config, options, provider_name, options.on_retry)
    return decode_json_response(
        response.status, response.body, provider_name, response.headers
    ), attempt
end

function ProviderHTTP.request_json_async(
    config,
    method,
    path,
    payload,
    options,
    provider_name,
    response_limit
)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end
    if type(options._aither_transport) ~= "table" then
        error(provider_name .. " asynchronous request requires a worker transport", 3)
    end

    local body = payload and JSON.encode(payload) or ""
    local http_options = request_options(config, options, provider_name, response_limit)
    local response, attempt = execute_with_retry(function()
        return call_transport(provider_name, function()
            return HTTP.open_stream(
                options._aither_transport,
                config.base_url .. path,
                method,
                headers_for(config, payload ~= nil),
                body,
                http_options
            )
        end)
    end, config, options, provider_name, options.on_retry)
    local response_body = read_and_close(response, provider_name)
    return decode_json_response(
        response.status, response_body, provider_name, response.headers
    ), attempt
end

function ProviderHTTP.open_stream(config, path, payload, options, provider_name)
    options = options or {}
    local http_options = request_options(config, options, provider_name)
    local body = JSON.encode(payload)
    local response, attempt = execute_with_retry(function()
        return call_transport(provider_name, function()
            return HTTP.open_stream(
                options and options._aither_transport or config.transport,
                config.base_url .. path,
                "POST",
                headers_for(config, true),
                body,
                http_options
            )
        end)
    end, config, options, provider_name, options.on_retry)
    if response.status >= 200 and response.status < 300 then
        return stream_response(response, provider_name), attempt
    end

    local response_body = read_and_close(response, provider_name)
    decode_json_response(response.status, response_body, provider_name, response.headers)
end

function ProviderHTTP.decode_json_response(status, body, provider_name, headers)
    return decode_json_response(status, body, provider_name, headers)
end

function ProviderHTTP.model_ready(config, _model, path, options, provider_name)
    local response = ProviderHTTP.request_json_async(
        config,
        "GET",
        path,
        nil,
        options,
        provider_name,
        math.min(config.max_response_bytes or 65536, 65536)
    )
    return Validation.is_non_empty_string(response.id)
end

function ProviderHTTP.url_component(value)
    return (value:gsub("([^A-Za-z0-9_.~-])", function(character)
        return string.format("%%%02X", string.byte(character))
    end))
end

function ProviderHTTP.client(settings)
    return {
        configure = function(options, provider_name)
            return ProviderHTTP.configure(options, provider_name, settings)
        end,
        request_json = ProviderHTTP.request_json,
        request_json_async = ProviderHTTP.request_json_async,
        open_stream = ProviderHTTP.open_stream,
        model_ready = ProviderHTTP.model_ready,
        url_component = ProviderHTTP.url_component
    }
end

--- Shared bounded retry policy for provider attempts. The bundled HTTP
--- providers run their transport call through it; the fake provider runs
--- scripted attempts through the same policy so retry scenarios behave
--- identically offline.
ProviderHTTP.execute_with_retry = execute_with_retry

return ProviderHTTP
