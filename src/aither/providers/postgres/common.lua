local NativeTransport = require("aither.transport.native")

local PostgresCommon = {}

local function is_finite_positive(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value > 0
end

local function validate_identifier(value, label)
    if type(value) ~= "string"
        or #value > 63
        or not value:match("^[A-Za-z_][A-Za-z0-9_]*$") then
        error(label .. " must be a simple SQL identifier", 3)
    end
    return '"' .. value .. '"'
end

local function normalize_timeout(value, fallback, label)
    if value == nil then
        value = fallback
    end
    if not is_finite_positive(value) then
        error(label .. " must be a positive number of seconds", 3)
    end
    return value
end

function PostgresCommon.validate_connection_options(options)
    if type(options) ~= "table" then
        error("PostgreSQL provider options must be a table", 2)
    end
    if type(options.database) ~= "string" or options.database:match("^%s*$") then
        error("PostgreSQL database must be a non-empty string", 2)
    end
    if type(options.user) ~= "string" or options.user:match("^%s*$") then
        error("PostgreSQL user must be a non-empty string", 2)
    end
    if options.host ~= nil
        and (type(options.host) ~= "string" or options.host:match("^%s*$")) then
        error("PostgreSQL host must be a non-empty string", 2)
    end
    local port = options.port
    if port == nil then
        port = 5432
    end
    if type(port) ~= "number"
        or port % 1 ~= 0
        or port < 1
        or port > 65535 then
        error("PostgreSQL port must be an integer between 1 and 65535", 2)
    end
    if options.password ~= nil and type(options.password) ~= "string" then
        error("PostgreSQL password must be a string when provided", 2)
    end
    if options.ssl ~= nil and type(options.ssl) ~= "boolean" then
        error("PostgreSQL ssl must be a boolean", 2)
    end
    if options.ssl_verify ~= nil and type(options.ssl_verify) ~= "boolean" then
        error("PostgreSQL ssl_verify must be a boolean", 2)
    end
    if options.ssl_verify == true and options.ssl ~= true then
        error("PostgreSQL ssl_verify requires ssl = true", 2)
    end
    if options.ssl_ca_file ~= nil and type(options.ssl_ca_file) ~= "string" then
        error("PostgreSQL ssl_ca_file must be a string", 2)
    end
    if options.application_name ~= nil
        and (type(options.application_name) ~= "string"
            or options.application_name:match("^%s*$")) then
        error("PostgreSQL application_name must be a non-empty string", 2)
    end

    return {
        host = options.host or "127.0.0.1",
        port = port,
        database = options.database,
        user = options.user,
        password = options.password,
        ssl = options.ssl == true,
        ssl_verify = options.ssl_verify == true
            or (options.ssl == true and options.ssl_verify == nil),
        ssl_ca_file = options.ssl_ca_file,
        application_name = options.application_name or "aither"
    }
end

function PostgresCommon.operation_timeouts(call_options, provider_options)
    if call_options ~= nil and type(call_options) ~= "table" then
        error("PostgreSQL operation options must be a table", 2)
    end
    call_options = call_options or {}
    local fallback = provider_options.timeout or 30
    local timeout = normalize_timeout(
        call_options.timeout,
        fallback,
        "PostgreSQL operation timeout"
    )
    local total_timeout = normalize_timeout(
        call_options.total_timeout,
        call_options.timeout or provider_options.total_timeout or timeout,
        "PostgreSQL total timeout"
    )
    return math.max(1, math.floor(timeout * 1000)),
        math.max(1, math.floor(total_timeout * 1000))
end

local function create_timeout_socket(socket, timeout_ms, deadline)
    local proxy = {}
    setmetatable(proxy, {
        __index = function(_, method_name)
            local method = socket[method_name]
            if type(method) ~= "function" then
                return method
            end

            if method_name == "settimeout" then
                return function(_, new_timeout_ms, ...)
                    timeout_ms = new_timeout_ms
                    return method(socket, new_timeout_ms, ...)
                end
            end

            if method_name == "connect"
                or method_name == "send"
                or method_name == "receive"
                or method_name == "sslhandshake" then
                return function(_, ...)
                    local remaining_ms = deadline() - NativeTransport.monotonic_ms()
                    if remaining_ms <= 0 then
                        return nil, "PostgreSQL total timeout exceeded"
                    end

                    local effective_timeout = math.min(timeout_ms, remaining_ms)
                    local timeout_ok, timeout_error = pcall(
                        socket.settimeout,
                        socket,
                        effective_timeout
                    )
                    if not timeout_ok then
                        return nil, timeout_error
                    end
                    return method(socket, ...)
                end
            end

            return function(_, ...)
                return method(socket, ...)
            end
        end
    })
    return proxy
end

function PostgresCommon.with_connection(options, call_options, callback)
    local connection_options = PostgresCommon.validate_connection_options(options)
    local timeout_ms, total_timeout_ms =
        PostgresCommon.operation_timeouts(call_options, options)

    local ok, pgmoon = pcall(require, "pgmoon")
    if not ok then
        error(
            "PostgreSQL stores require pgmoon and its LuaSocket dependencies: "
                .. tostring(pgmoon),
            2
        )
    end
    local factory = type(pgmoon) == "table" and pgmoon.new or nil
    local factory_metatable = type(factory) == "table" and getmetatable(factory) or nil
    if type(factory) ~= "function"
        and (type(factory_metatable) ~= "table"
            or type(factory_metatable.__call) ~= "function") then
        error("The pgmoon module must expose a callable new(options)", 2)
    end

    local client_options = {
        host = connection_options.host,
        port = tostring(connection_options.port),
        database = connection_options.database,
        user = connection_options.user,
        password = connection_options.password,
        ssl = connection_options.ssl,
        ssl_required = connection_options.ssl,
        ssl_verify = connection_options.ssl_verify,
        socket_type = "luasocket",
        application_name = connection_options.application_name
    }
    if connection_options.ssl then
        client_options.luasec_opts = {
            mode = "client",
            protocol = "any",
            verify = connection_options.ssl_verify and "peer" or "none",
            cafile = connection_options.ssl_ca_file,
            host = connection_options.ssl_verify and connection_options.host or nil,
            options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" }
        }
    end

    local client_ok, client = pcall(function()
        return factory(client_options)
    end)
    if not client_ok then
        error("Unable to create PostgreSQL client: " .. tostring(client), 2)
    end
    if type(client) ~= "table"
        or type(client.connect) ~= "function"
        or type(client.query) ~= "function"
        or type(client.settimeout) ~= "function"
        or type(client.sock) ~= "table" then
        error("pgmoon returned an invalid PostgreSQL client", 2)
    end

    local deadline_at = NativeTransport.monotonic_ms() + total_timeout_ms
    local raw_socket = client.sock
    client.sock = create_timeout_socket(raw_socket, timeout_ms, function()
        return deadline_at
    end)
    client:settimeout(timeout_ms)

    local operation_ok, result = pcall(function()
        local connected, connect_error = client:connect()
        if connected ~= true then
            error("PostgreSQL connection failed: " .. tostring(connect_error), 0)
        end
        return callback(client)
    end)

    local close_ok, close_result, close_error = pcall(function()
        return client.sock:close()
    end)
    local close_failure
    if not close_ok then
        close_failure = tostring(close_result)
    elseif close_result == false or (close_result == nil and close_error ~= nil) then
        close_failure = tostring(close_error or "socket close returned false")
    end

    if not operation_ok then
        local failure = tostring(result)
        if close_failure then
            failure = failure .. "; PostgreSQL socket close failed: " .. close_failure
        end
        error(failure, 2)
    end
    if close_failure then
        error("PostgreSQL socket close failed: " .. close_failure, 2)
    end
    return result
end

function PostgresCommon.query(client, statement, ...)
    local result, query_error = client:query(statement, ...)
    if result == nil then
        error("PostgreSQL query failed: " .. tostring(query_error), 2)
    end
    return result
end

function PostgresCommon.transaction(client, callback)
    PostgresCommon.query(client, "BEGIN")
    local operation_ok, result = pcall(callback)
    if not operation_ok then
        local rollback_ok, rollback_error = pcall(
            PostgresCommon.query,
            client,
            "ROLLBACK"
        )
        if not rollback_ok then
            error(
                tostring(result) .. "; PostgreSQL rollback failed: "
                    .. tostring(rollback_error),
                2
            )
        end
        error(result, 2)
    end

    local commit_ok, commit_error = pcall(
        PostgresCommon.query,
        client,
        "COMMIT"
    )
    if not commit_ok then
        error("PostgreSQL commit failed: " .. tostring(commit_error), 2)
    end
    return result
end

function PostgresCommon.qualified_table(schema, table_name)
    return validate_identifier(schema, "PostgreSQL schema")
        .. "." .. validate_identifier(table_name, "PostgreSQL table name")
end

function PostgresCommon.quote_identifier(value, label)
    return validate_identifier(value, label)
end

function PostgresCommon.ensure_migration_table(client, schema)
    local quoted_schema = validate_identifier(schema, "PostgreSQL schema")
    PostgresCommon.query(client, "CREATE SCHEMA IF NOT EXISTS " .. quoted_schema)
    PostgresCommon.query(client, [[
        CREATE TABLE IF NOT EXISTS ]] .. quoted_schema .. [[.schema_migrations (
            component text PRIMARY KEY,
            version integer NOT NULL CHECK (version > 0),
            applied_at timestamptz NOT NULL DEFAULT transaction_timestamp()
        )
    ]])
end

function PostgresCommon.apply_migration(client, schema, component, version, statements)
    local migration_table = PostgresCommon.qualified_table(schema, "schema_migrations")
    return PostgresCommon.transaction(client, function()
        PostgresCommon.query(
            client,
            "SELECT pg_advisory_xact_lock(hashtext($1))",
            schema .. ":" .. component
        )
        local rows = PostgresCommon.query(
            client,
            "SELECT version FROM " .. migration_table .. " WHERE component = $1",
            component
        )
        local current_version = rows[1] and tonumber(rows[1].version) or 0
        if current_version > version then
            error("PostgreSQL " .. component .. " schema version is newer than supported", 0)
        end
        if current_version == version then
            return false
        end

        for _, statement in ipairs(statements) do
            PostgresCommon.query(client, statement)
        end
        PostgresCommon.query(
            client,
            [[
                INSERT INTO ]] .. migration_table .. [[ (component, version)
                VALUES ($1, $2)
                ON CONFLICT (component) DO UPDATE SET
                    version = EXCLUDED.version,
                    applied_at = transaction_timestamp()
            ]],
            component,
            version
        )
        return true
    end)
end

function PostgresCommon.validate_positive_integer(value, label)
    if type(value) ~= "number"
        or value ~= value
        or value == math.huge
        or value == -math.huge
        or value % 1 ~= 0
        or value <= 0 then
        error(label .. " must be a positive integer", 3)
    end
end

function PostgresCommon.validate_dense_array(value, label)
    if type(value) ~= "table" then
        error(label .. " must be a dense array", 3)
    end
    local length = #value
    local count = 0
    for index in pairs(value) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > length then
            error(label .. " must be a dense array", 3)
        end
        count = count + 1
    end
    if count ~= length then
        error(label .. " must be a dense array", 3)
    end
    return length
end

function PostgresCommon.validate_session_id(session_id)
    if type(session_id) ~= "string" or session_id:match("^%s*$") then
        error("PostgreSQL SessionStore session_id must be a non-empty string", 3)
    end
end

function PostgresCommon.validate_message(message, role)
    if type(message) ~= "table"
        or message.role ~= role
        or (type(message.content) ~= "string"
            and type(message.content) ~= "table") then
        error("PostgreSQL SessionStore requires a " .. role .. " message", 3)
    end
end

return PostgresCommon
