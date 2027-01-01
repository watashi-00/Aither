local NativeTransport = require("aither.transport.native")
local Validation = require("aither.utils.validation")
local Wire = require("aither.providers.postgres.wire")
local Cancellation = require("aither.transport.cancellation")
local Errors = require("aither.errors")

-- The wire client runs over the native transport. Tests may substitute a
-- transport double with the same surface; this is internal and not a
-- public provider option.
local transport = NativeTransport

local PostgresCommon = {}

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
    if not Validation.is_finite_positive_number(value) then
        error(label .. " must be a positive number of seconds", 3)
    end
    return value
end

function PostgresCommon.validate_connection_options(options)
    if type(options) ~= "table" then
        error("PostgreSQL provider options must be a table", 2)
    end
    if not Validation.is_non_empty_string(options.database) then
        error("PostgreSQL database must be a non-empty string", 2)
    end
    if not Validation.is_non_empty_string(options.user) then
        error("PostgreSQL user must be a non-empty string", 2)
    end
    if options.host ~= nil
        and not Validation.is_non_empty_string(options.host) then
        error("PostgreSQL host must be a non-empty string", 2)
    end
    local port = options.port
    if port == nil then
        port = 5432
    end
    if not Validation.is_integer_in_range(port, 1, 65535) then
        error("PostgreSQL port must be an integer between 1 and 65535", 2)
    end
    port = PostgresCommon.normalize_positive_integer(port, "PostgreSQL port")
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
        and not Validation.is_non_empty_string(options.application_name) then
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

function PostgresCommon._set_transport_for_tests(replacement)
    transport = replacement or NativeTransport
end

function PostgresCommon.with_connection(options, call_options, callback)
    -- The native token is attached to the socket, so cancelling shuts
    -- it down mid-query; the predicate form only checks at entry,
    -- because this adapter cannot run on the worker transport (the
    -- wire protocol needs several request rounds on one channel).
    Cancellation.check(call_options, "PostgreSQL store")
    local connection_options = PostgresCommon.validate_connection_options(options)
    local timeout_ms, total_timeout_ms =
        PostgresCommon.operation_timeouts(call_options, options)

    local client, connect_error = Wire.connect(
        transport, connection_options, timeout_ms, total_timeout_ms,
        call_options and call_options._aither_cancel_token or nil)
    if not client then
        Cancellation.check(call_options, "PostgreSQL store")
        error(Errors.new("persistence_failed", {
            provider = "postgres",
            message = "PostgreSQL connection failed: "
                .. tostring(connect_error),
            retryable = true
        }), 0)
    end

    local operation_ok, result = pcall(callback, client)
    local close_ok, close_error = client:close()

    if not operation_ok then
        if Cancellation.is_cancelled(call_options) then
            error(Cancellation.error("PostgreSQL store"), 0)
        end
        if Errors.is(result) then
            -- A structured failure (persistence_failed from a query,
            -- a coded validation error) keeps its code across the
            -- connection boundary instead of flattening to a string.
            error(result, 0)
        end
        local failure = tostring(result)
        if not close_ok then
            failure = failure .. "; PostgreSQL connection close failed: "
                .. tostring(close_error)
        end
        error(failure, 2)
    end
    if not close_ok then
        error("PostgreSQL connection close failed: " .. tostring(close_error), 2)
    end
    return result
end

function PostgresCommon.query(client, statement, ...)
    local result, query_error = client:query(statement, ...)
    if result == nil then
        error(Errors.new("persistence_failed", {
            provider = "postgres",
            message = "PostgreSQL query failed: "
                .. tostring(query_error),
            retryable = true
        }), 0)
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
    version = PostgresCommon.normalize_positive_integer(
        version, "PostgreSQL schema migration version")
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

-- SDK numbers cross the host boundary as doubles, so an integer option
-- such as dimensions, port, limit, or max_turns arrives in Lua as a
-- float (768.0, not 768). Normalizing validated integers back to Lua
-- integers at this boundary keeps every downstream use safe: bind
-- parameters, SQL text interpolation such as vector(768), migration
-- component names, and type-name comparisons. Values too large for a
-- Lua integer keep their float form and fail at the server as before.
function PostgresCommon.normalize_positive_integer(value, label)
    if not Validation.is_positive_integer(value) then
        error(label .. " must be a positive integer", 3)
    end
    if math.tointeger then
        return math.tointeger(value) or value
    end
    return math.floor(value)
end

function PostgresCommon.validate_dense_array(value, label)
    if type(value) ~= "table" then
        error(label .. " must be a dense array", 3)
    end
    local is_dense, length = Validation.is_dense_array(value)
    if not is_dense then
        error(label .. " must be a dense array", 3)
    end
    return length
end

function PostgresCommon.validate_session_id(session_id)
    if not Validation.is_non_empty_string(session_id) then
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
