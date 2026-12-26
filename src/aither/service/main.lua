local HostBootstrap = require("aither.host.bootstrap")
local HTTPServer = require("aither.service.http_server")
local Metrics = require("aither.service.metrics")
local Routes = require("aither.service.routes")
local ServiceUtils = require("aither.service.utils")
local NativeTransport = require("aither.transport.native")
local Validation = require("aither.utils.validation")

local Service = {}

local function environment(name, default)
    local value = os.getenv(name)
    if value == nil or value == "" then
        return default
    end
    return value
end

local function environment_secret(name)
    local value = environment(name, nil)
    local file_path = environment(name .. "_FILE", nil)
    if value and file_path then
        error(name .. " and " .. name .. "_FILE cannot both be set", 3)
    end
    if value then
        if not Validation.is_non_empty_string(value) or value:find("[\r\n]") then
            error(name .. " must be a non-empty single-line value", 3)
        end
        return value
    end
    if not file_path then
        return nil
    end

    local secret_file, open_error = io.open(file_path, "rb")
    if not secret_file then
        error("Unable to read " .. name .. "_FILE: " .. tostring(open_error), 3)
    end
    local secret, read_error = secret_file:read("*a")
    local close_ok, close_error = secret_file:close()
    if secret == nil then
        error("Unable to read " .. name .. "_FILE: " .. tostring(read_error), 3)
    end
    if not close_ok then
        error("Unable to close " .. name .. "_FILE: " .. tostring(close_error), 3)
    end
    secret = secret:gsub("[\r\n]+$", "")
    if not Validation.is_non_empty_string(secret) then
        error(name .. "_FILE must contain a non-empty value", 3)
    end
    if secret:find("[\r\n]") then
        error(name .. "_FILE must contain a single-line value", 3)
    end
    return secret
end

local function environment_integer(name, default, minimum, maximum)
    local value = environment(name, nil)
    if value == nil then
        return default
    end
    local number = tonumber(value)
    if not Validation.is_integer_in_range(number, minimum, maximum) then
        error(name .. " must be an integer between " .. minimum .. " and " .. maximum, 3)
    end
    return number
end

local function environment_positive_number(name, default)
    local value = environment(name, nil)
    if value == nil then
        return default
    end
    local number = tonumber(value)
    if not Validation.is_finite_positive_number(number) then
        error(name .. " must be a finite positive number", 3)
    end
    return number
end

local function running_in_container()
    for _, path in ipairs({ "/.dockerenv", "/run/.containerenv" }) do
        local marker = io.open(path, "r")
        if marker then
            marker:close()
            return true
        end
    end
    return false
end

local function service_token_from_environment()
    local token = environment_secret("AITHER_SERVICE_TOKEN")
    if token ~= nil and not Validation.is_bearer_token(token) then
        error("AITHER_SERVICE_TOKEN must be a bearer token of between 32 and 1024 bytes", 3)
    end
    return token
end

-- One environment token per scope, each with the usual _FILE form.
-- AITHER_SERVICE_TOKEN remains the legacy full-access token.
local SCOPED_TOKEN_ENVIRONMENT = {
    { scope = "observe", name = "AITHER_SERVICE_OBSERVE_TOKEN" },
    { scope = "data", name = "AITHER_SERVICE_DATA_TOKEN" },
    { scope = "tools", name = "AITHER_SERVICE_TOOLS_TOKEN" },
    { scope = "admin", name = "AITHER_SERVICE_ADMIN_TOKEN" }
}

local function scoped_tokens_from_environment()
    local tokens = {}
    for _, entry in ipairs(SCOPED_TOKEN_ENVIRONMENT) do
        local token = environment_secret(entry.name)
        if token ~= nil then
            if not Validation.is_bearer_token(token) then
                error(
                    entry.name .. " must be a non-empty bearer token "
                        .. "of between 32 and 1024 bytes",
                    3
                )
            end
            tokens[#tokens + 1] = {
                token = token,
                scopes = { entry.scope }
            }
        end
    end
    return tokens
end

local function allow_no_auth_from_environment()
    local value = environment("AITHER_SERVICE_ALLOW_NO_AUTH", nil)
    if value == nil then
        return false
    end
    if value ~= "1" then
        error("AITHER_SERVICE_ALLOW_NO_AUTH must be '1' when set", 3)
    end
    return true
end

local function default_config()
    local deployment = environment("AITHER_SERVICE_DEPLOYMENT", "VM")
    local host = environment(
        "AITHER_SERVICE_HOST",
        deployment == "DOCKER" and "0.0.0.0" or "127.0.0.1"
    )
    local model = environment("AITHER_EMBEDDING_MODEL", nil)
    local embedding
    if Validation.is_non_empty_string(model) then
        local provider = environment("AITHER_EMBEDDING_PROVIDER", "ollama")
        local base_url = environment("AITHER_EMBEDDING_BASE_URL", nil)
        embedding = {
            provider = provider,
            model = model,
            base_url = base_url
        }
        local module_path = environment("AITHER_EMBEDDING_MODULE", nil)
        if module_path then
            embedding.module_path = module_path
        end
    end

    local chat_model = environment("AITHER_CHAT_MODEL", nil)
    local chat
    if Validation.is_non_empty_string(chat_model) then
        local provider = environment("AITHER_CHAT_PROVIDER", "ollama")
        local base_url = environment("AITHER_CHAT_BASE_URL", nil)
        chat = {
            provider = provider,
            model = chat_model,
            base_url = base_url
        }
        local module_path = environment("AITHER_CHAT_MODULE", nil)
        if module_path then
            chat.module_path = module_path
        end
    end

    return {
        deployment = deployment,
        host = host,
        backlog = environment_integer("AITHER_SERVICE_BACKLOG", 512, 1, 1024),
        port = environment_integer("AITHER_SERVICE_PORT", 8080, 0, 65535),
        request_timeout_ms = environment_integer(
            "AITHER_SERVICE_REQUEST_TIMEOUT_MS",
            30000,
            1,
            4294967295
        ),
        header_timeout_ms = environment_integer(
            "AITHER_SERVICE_HEADER_TIMEOUT_MS",
            5000,
            1,
            4294967295
        ),
        max_request_bytes = environment_integer(
            "AITHER_SERVICE_MAX_REQUEST_BYTES",
            1024 * 1024,
            1,
            1024 * 1024
        ),
        max_batch_size = environment_integer(
            "AITHER_SERVICE_MAX_BATCH_SIZE",
            64,
            1,
            64
        ),
        max_results = environment_integer(
            "AITHER_SERVICE_MAX_RESULTS",
            100,
            1,
            100
        ),
        max_concurrent_requests = environment_integer(
            "AITHER_SERVICE_MAX_CONCURRENT_REQUESTS",
            128,
            1,
            1024
        ),
        log_format = environment("AITHER_LOG_FORMAT", "json"),
        persistence_retry_interval_ms = environment_integer(
            "AITHER_SERVICE_PERSISTENCE_RETRY_INTERVAL_MS",
            1000,
            100,
            60000
        ),
        worker_count = environment_integer("AITHER_SERVICE_WORKER_COUNT", 4, 1, 256),
        runtime = {
            timeout = environment_positive_number(
                "AITHER_SERVICE_OPERATION_TIMEOUT_SECONDS",
                30
            ),
            chat = chat,
            embedding = embedding,
            vector_store = {
                provider = "memory"
            }
        }
    }
end

local function merge_tables(defaults, overrides)
    for key, value in pairs(overrides) do
        if type(defaults[key]) == "table" and type(value) == "table" then
            merge_tables(defaults[key], value)
        else
            defaults[key] = value
        end
    end
    return defaults
end

local ROOT_CONFIG_KEYS = {
    deployment = true,
    host = true,
    backlog = true,
    port = true,
    request_timeout_ms = true,
    header_timeout_ms = true,
    max_request_bytes = true,
    max_batch_size = true,
    max_results = true,
    max_concurrent_requests = true,
    log_format = true,
    persistence_retry_interval_ms = true,
    worker_count = true,
    service_token = true,
    service_tokens = true,
    allow_no_auth = true,
    runtime = true,
    extensions = true
}

local RUNTIME_CONFIG_KEYS = {
    aitherons_enabled = true,
    max_resident_aitherons = true,
    max_aitheron_history_turns = true,
    timeout = true,
    total_timeout = true,
    concurrency = true,
    chat = true,
    embedding = true,
    vector_store = true,
    session_store = true,
    tools = true
}

local CONCURRENCY_CONFIG_KEYS = {
    max_in_flight = true,
    max_queued = true,
    max_pending_events = true,
    worker_count = true,
    provider_limits = true
}

local function reject_unknown_keys(values, allowed, prefix)
    for key in pairs(values) do
        if not allowed[key] then
            error(
                "Unknown service configuration key: "
                    .. prefix
                    .. tostring(key),
                3
            )
        end
    end
end

local function validate_config_keys(config)
    reject_unknown_keys(config, ROOT_CONFIG_KEYS, "")
    if config.extensions ~= nil and type(config.extensions) ~= "table" then
        error("Service extensions configuration must be a table", 3)
    end
    if type(config.runtime) ~= "table" then
        return
    end
    reject_unknown_keys(config.runtime, RUNTIME_CONFIG_KEYS, "runtime.")
    if type(config.runtime.concurrency) == "table" then
        reject_unknown_keys(
            config.runtime.concurrency,
            CONCURRENCY_CONFIG_KEYS,
            "runtime.concurrency."
        )
    end
end

local function load_config()
    local config = default_config()
    local path = environment("AITHER_SERVICE_CONFIG", nil)
    local custom_config
    if path ~= nil then
        local chunk, load_error = loadfile(path)
        if not chunk then
            error("Unable to load service configuration '" .. path .. "': " .. load_error, 2)
        end
        local ok
        ok, custom_config = pcall(chunk)
        if not ok then
            error("Service configuration failed: " .. tostring(custom_config), 2)
        end
        if type(custom_config) ~= "table" then
            error("Service configuration file must return a table", 2)
        end
        merge_tables(config, custom_config)
    end

    local embedding = config.runtime and config.runtime.embedding
    if type(embedding) == "table" then
        local api_key = environment_secret("AITHER_EMBEDDING_API_KEY")
        if api_key then
            embedding.api_key = api_key
        end
    else
        environment_secret("AITHER_EMBEDDING_API_KEY")
    end
    local chat = config.runtime and config.runtime.chat
    if type(chat) == "table" then
        local api_key = environment_secret("AITHER_CHAT_API_KEY")
        if api_key then
            chat.api_key = api_key
        end
    else
        environment_secret("AITHER_CHAT_API_KEY")
    end
    config.service_token = service_token_from_environment()
    config.service_tokens = config.service_tokens or {}
    for _, entry in ipairs(scoped_tokens_from_environment()) do
        config.service_tokens[#config.service_tokens + 1] = entry
    end
    if #config.service_tokens == 0 then
        config.service_tokens = nil
    end
    config.allow_no_auth = allow_no_auth_from_environment()
    return config
end

local function validate_config(config)
    if type(config) ~= "table" then
        error("Service configuration must be a table", 3)
    end
    validate_config_keys(config)
    if config.deployment ~= "VM" and config.deployment ~= "DOCKER" then
        error("Service deployment must be VM or DOCKER", 3)
    end
    if config.deployment == "VM"
        and config.host ~= "127.0.0.1"
        and config.host ~= "::1" then
        error("VM service must bind to 127.0.0.1 or ::1", 3)
    end
    if config.deployment == "DOCKER" and config.host ~= "0.0.0.0" then
        error("Docker service must bind to 0.0.0.0 inside its container", 3)
    end
    if config.allow_no_auth ~= nil and type(config.allow_no_auth) ~= "boolean" then
        error("Service allow_no_auth setting must be a boolean", 3)
    end
    if config.deployment == "DOCKER"
        and not config.service_token
        and not (type(config.service_tokens) == "table"
            and #config.service_tokens > 0)
        and config.allow_no_auth ~= true then
        error(
            "Docker deployment requires AITHER_SERVICE_TOKEN, a scoped "
                .. "service token, or their _FILE forms unless "
                .. "AITHER_SERVICE_ALLOW_NO_AUTH=1",
            3
        )
    end
    config.log_format = config.log_format or "json"
    if config.log_format ~= "json" and config.log_format ~= "keyvalue" then
        error("AITHER_LOG_FORMAT must be 'json' or 'keyvalue'", 3)
    end
    if config.deployment == "DOCKER" and not running_in_container() then
        error("DOCKER deployment is only allowed inside a container", 3)
    end
    if config.service_token ~= nil
        and not Validation.is_bearer_token(config.service_token) then
        error("Service token must be a bearer token of between 32 and 1024 bytes", 3)
    end
    if config.service_tokens ~= nil then
        if type(config.service_tokens) ~= "table" then
            error("Service service_tokens must be an array", 3)
        end
        local scopes = {
            observe = true, data = true, tools = true, admin = true
        }
        for _, entry in ipairs(config.service_tokens) do
            if type(entry) ~= "table"
                or not Validation.is_bearer_token(entry.token)
                or type(entry.scopes) ~= "table"
                or #entry.scopes == 0 then
                error(
                    "Service service_tokens entries require a bearer "
                        .. "token and a non-empty scopes array",
                    3
                )
            end
            for _, scope in ipairs(entry.scopes) do
                if not scopes[scope] then
                    error(
                        "Unknown service token scope: " .. tostring(scope),
                        3
                    )
                end
            end
        end
    end
    if type(config.runtime) ~= "table" then
        error("Service runtime configuration must be a table", 3)
    end
    if config.runtime.embedding == nil or type(config.runtime.embedding) ~= "table" then
        error("Service runtime requires an embedding provider configuration", 3)
    end
    if config.runtime.chat ~= nil and type(config.runtime.chat) ~= "table" then
        error("Service chat provider configuration must be a table", 3)
    end
    if config.runtime.tools ~= nil then
        if type(config.runtime.tools) ~= "table" then
            error("Service runtime.tools must be a table", 3)
        end
        for key in pairs(config.runtime.tools) do
            if key ~= "allow" then
                error(
                    "Service runtime.tools only supports allow; host "
                        .. "tools need an SDK dispatch channel the "
                        .. "standalone service does not have",
                    3
                )
            end
        end
        if config.runtime.tools.allow ~= nil then
            if type(config.runtime.tools.allow) ~= "table" then
                error("Service runtime.tools.allow must be an array", 3)
            end
            for _, name in ipairs(config.runtime.tools.allow) do
                if not Validation.is_non_empty_string(name) then
                    error(
                        "Service runtime.tools.allow must contain only "
                            .. "non-empty tool names",
                        3
                    )
                end
            end
        end
    end
    if config.runtime.vector_store == nil then
        config.runtime.vector_store = { provider = "memory" }
    end
    config.port = config.port or 8080
    config.backlog = config.backlog or 512
    config.request_timeout_ms = config.request_timeout_ms or 30000
    config.max_request_bytes = config.max_request_bytes or 1024 * 1024
    config.max_batch_size = config.max_batch_size or 64
    config.max_results = config.max_results or 100
    config.header_timeout_ms = config.header_timeout_ms or 5000
    config.max_concurrent_requests = config.max_concurrent_requests or 128
    config.persistence_retry_interval_ms =
        config.persistence_retry_interval_ms or 1000
    config.worker_count = config.worker_count or 4
    config.runtime.timeout = config.runtime.timeout or 30
    config.runtime.total_timeout = config.runtime.total_timeout
        or config.runtime.timeout

    local function validate_integer(value, minimum, maximum, name)
        if not Validation.is_integer_in_range(value, minimum, maximum) then
            error(name .. " must be an integer between " .. minimum .. " and " .. maximum, 3)
        end
    end
    validate_integer(config.port, 0, 65535, "Service port")
    validate_integer(config.backlog, 1, 1024, "Service backlog")
    validate_integer(config.request_timeout_ms, 1, 4294967295, "Service request timeout")
    validate_integer(config.header_timeout_ms, 1, 4294967295, "Service header timeout")
    validate_integer(config.max_request_bytes, 1, 1024 * 1024, "Service request body limit")
    validate_integer(config.max_batch_size, 1, 64, "Service batch size limit")
    validate_integer(config.max_results, 1, 100, "Service result limit")
    validate_integer(
        config.max_concurrent_requests,
        1,
        1024,
        "Service maximum concurrent requests"
    )
    validate_integer(
        config.persistence_retry_interval_ms,
        100,
        60000,
        "Service persistence retry interval"
    )
    validate_integer(config.worker_count, 1, 256, "Service worker count")
    if config.worker_count > config.max_concurrent_requests then
        error("Service worker count must not exceed maximum concurrent requests", 3)
    end

    for _, timeout in ipairs({
        config.runtime.timeout,
        config.runtime.total_timeout
    }) do
        if not Validation.is_finite_positive_number(timeout) then
            error("Service Runtime timeouts must be finite positive numbers", 3)
        end
    end
end

function Service.load_config()
    local config = load_config()
    validate_config(config)
    return config
end

function Service.run(config)
    config = config or Service.load_config()
    validate_config(config)

    local runtime = HostBootstrap(config.runtime)
    local metrics = Metrics.new()
    local server
    local operation_ok, operation_error = xpcall(function()
        if config.extensions then
            local extensions = runtime:load_extensions(config.extensions)
            io.stdout:write("Aither extensions initialized: ", #extensions, "\n")
            for _, extension in ipairs(extensions) do
                if extension.state == "STARTED" then
                    io.stdout:write(
                        "Aither extension started: ",
                        tostring(extension.name),
                        "\n"
                    )
                else
                    io.stderr:write(
                        "Aither extension failed: ",
                        tostring(extension.name),
                        ": ",
                        tostring(extension.error),
                        "\n"
                    )
                    io.stderr:flush()
                end
            end
            io.stdout:flush()
        end
        runtime:prepare()
        local route_options = {
            max_batch_size = config.max_batch_size,
            max_results = config.max_results,
            metrics = metrics
        }
        Routes.validate(runtime, route_options)
        runtime:start()
        NativeTransport.install_shutdown_handlers()
        server = HTTPServer.new(
            Routes.new(runtime, route_options),
            {
                host = config.host,
                port = config.port,
                backlog = config.backlog,
                request_timeout_ms = config.request_timeout_ms,
                header_timeout_ms = config.header_timeout_ms,
                max_request_bytes = config.max_request_bytes,
                max_concurrent_requests = config.max_concurrent_requests,
                worker_count = config.worker_count,
                service_token = config.service_token,
                service_tokens = config.service_tokens,
                log_format = config.log_format,
                metrics = metrics
            }
        )

        io.stdout:write(
            "Aither service listening on ",
            config.host,
            ":",
            server:port(),
            " (",
            config.deployment,
            ")\n"
        )
        io.stdout:flush()

        local retry_interval_ms = config.persistence_retry_interval_ms
        local next_persistence_retry_ms = NativeTransport.monotonic_ms()
            + retry_interval_ms
        local previous_pending = {}
        server:run(NativeTransport.shutdown_requested, function()
            local now = NativeTransport.monotonic_ms()
            if now < next_persistence_retry_ms or server.active_count > 0 then
                return
            end
            next_persistence_retry_ms = now + retry_interval_ms

            for capability, result in pairs(runtime:retry_persistence()) do
                local previous = previous_pending[capability]
                if result.remaining > 0 and result.remaining ~= previous then
                    io.stderr:write(
                        "Aither ",
                        capability,
                        " outbox has ",
                        tostring(result.remaining),
                        " pending operation(s)\n"
                    )
                elseif result.remaining == 0 and previous and previous > 0 then
                    io.stdout:write(
                        "Aither ",
                        capability,
                        " outbox delivery recovered\n"
                    )
                end
                previous_pending[capability] = result.remaining
            end
        end)
    end, debug.traceback)

    local cleanup_errors = {}
    if server then
        local close_ok, close_error = pcall(function()
            server:close()
        end)
        if not close_ok then
            cleanup_errors[#cleanup_errors + 1] = "HTTP server close failed: " .. tostring(close_error)
        end
    end
    if runtime:status() == "RUNNING" then
        local stop_ok, stop_error = pcall(function()
            runtime:stop()
        end)
        if not stop_ok then
            cleanup_errors[#cleanup_errors + 1] = "Runtime stop failed: " .. tostring(stop_error)
        end
    elseif runtime:status() == "CREATED" then
        local dispose_ok, dispose_error = pcall(function()
            runtime:dispose_unstarted()
        end)
        if not dispose_ok then
            cleanup_errors[#cleanup_errors + 1] =
                "Unstarted Runtime cleanup failed: " .. tostring(dispose_error)
        end
    end

    if not operation_ok then
        cleanup_errors[#cleanup_errors + 1] = tostring(operation_error)
    end
    if #cleanup_errors > 0 then
        error(table.concat(cleanup_errors, "\n"), 0)
    end
end

return Service
