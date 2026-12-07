local HTTP = require("aither.protocols.http")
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
    if type(options.model) ~= "string" or options.model:match("^%s*$") then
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
    if api_key ~= nil and (type(api_key) ~= "string"
        or api_key:match("^%s*$")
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
    if not Validation.is_finite_number(timeout) or timeout <= 0 then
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
    local kind = "transport"
    if is_timeout then
        kind = "timeout"
    end
    if is_busy then
        kind = "busy"
    end
    return Errors.new(kind, {
        provider = provider_name,
        message = message,
        retryable = true
    })
end

local function call_transport(provider_name, callback)
    local ok, response = pcall(callback)
    if not ok then
        error(transport_failure(provider_name, response), 0)
    end
    return response
end

local function decode_json_response(status, body, provider_name)
    local decoded_ok, decoded_body = pcall(JSON.decode, body)
    if status < 200 or status >= 300 then
        error(Errors.new("upstream_http", {
            provider = provider_name,
            status = status,
            message = provider_name .. " API returned HTTP " .. status
                .. (error_detail(body) or ""),
            retryable = status >= 500
        }), 3)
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
    local body = payload and JSON.encode(payload) or ""
    local http_options = request_options(config, options, provider_name)
    local response = call_transport(provider_name, function()
        return HTTP.request(
            config.transport,
            config.base_url .. path,
            method,
            headers_for(config, payload ~= nil),
            body,
            http_options
        )
    end)
    return decode_json_response(response.status, response.body, provider_name)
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
    local response = call_transport(provider_name, function()
        return HTTP.open_stream(
            options._aither_transport,
            config.base_url .. path,
            method,
            headers_for(config, payload ~= nil),
            body,
            http_options
        )
    end)
    local response_body = read_and_close(response, provider_name)
    return decode_json_response(response.status, response_body, provider_name)
end

function ProviderHTTP.open_stream(config, path, payload, options, provider_name)
    local http_options = request_options(config, options, provider_name)
    local body = JSON.encode(payload)
    local response = call_transport(provider_name, function()
        return HTTP.open_stream(
            options and options._aither_transport or config.transport,
            config.base_url .. path,
            "POST",
            headers_for(config, true),
            body,
            http_options
        )
    end)
    if response.status >= 200 and response.status < 300 then
        return stream_response(response, provider_name)
    end

    local body = read_and_close(response, provider_name)
    decode_json_response(response.status, body, provider_name)
end

function ProviderHTTP.decode_json_response(status, body, provider_name)
    return decode_json_response(status, body, provider_name)
end

function ProviderHTTP.model_ready(config, model, path, options, provider_name)
    local response = ProviderHTTP.request_json_async(
        config,
        "GET",
        path,
        nil,
        options,
        provider_name,
        math.min(config.max_response_bytes or 65536, 65536)
    )
    return type(response.id) == "string" and response.id == model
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

return ProviderHTTP
