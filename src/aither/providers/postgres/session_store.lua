local JSON = require("aither.codecs.json")
local Common = require("aither.providers.postgres.common")

local PostgresSessionStore = {}

local function options_for_store(options)
    if options == nil then
        options = {}
    end
    Common.validate_connection_options(options)
    local schema = options.schema or "aither"
    local sessions_table = options.sessions_table or "aitheron_sessions"
    local turns_table = options.turns_table or "aitheron_session_turns"
    local keys_table = options.turn_keys_table or "aitheron_session_turn_keys"

    return {
        schema = schema,
        sessions = Common.qualified_table(schema, sessions_table),
        turns = Common.qualified_table(schema, turns_table),
        keys = Common.qualified_table(schema, keys_table),
        component = "session:" .. sessions_table .. ":" .. turns_table
            .. ":" .. keys_table,
        raw_options = options
    }
end

local function max_turns(options)
    if type(options) ~= "table" then
        error("PostgreSQL SessionStore operation options must be a table", 3)
    end
    Common.validate_positive_integer(options.max_turns, "SessionStore max_turns")
    return options.max_turns
end

local function validate_idempotency_key(options)
    local key = options.idempotency_key
    if key ~= nil and (type(key) ~= "string" or key:match("^%s*$")) then
        error("SessionStore idempotency_key must be a non-empty string", 3)
    end
    return key
end

local function ensure_schema(client, store)
    Common.ensure_migration_table(client, store.schema)
    Common.apply_migration(
        client,
        store.schema,
        store.component,
        1,
        {
            "CREATE TABLE IF NOT EXISTS " .. store.sessions .. [[ (
                session_id text PRIMARY KEY,
                next_turn_index bigint NOT NULL DEFAULT 1
                    CHECK (next_turn_index > 0),
                created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
                updated_at timestamptz NOT NULL DEFAULT transaction_timestamp()
            )]],
            "CREATE TABLE IF NOT EXISTS " .. store.turns .. [[ (
                session_id text NOT NULL REFERENCES ]] .. store.sessions
                .. [[ (session_id) ON DELETE CASCADE,
                turn_index bigint NOT NULL CHECK (turn_index > 0),
                user_message jsonb NOT NULL
                    CHECK (COALESCE(user_message->>'role' = 'user', false)),
                assistant_message jsonb NOT NULL
                    CHECK (COALESCE(assistant_message->>'role' = 'assistant', false)),
                created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
                PRIMARY KEY (session_id, turn_index)
            )]],
            "CREATE TABLE IF NOT EXISTS " .. store.keys .. [[ (
                session_id text NOT NULL REFERENCES ]] .. store.sessions
                .. [[ (session_id) ON DELETE CASCADE,
                idempotency_key text NOT NULL,
                created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
                PRIMARY KEY (session_id, idempotency_key)
            )]]
        }
    )
end

local function with_store_connection(store, call_options, callback)
    return Common.with_connection(store.raw_options, call_options, function(client)
        ensure_schema(client, store)
        return callback(client)
    end)
end

function PostgresSessionStore.new(options)
    local store = options_for_store(options)
    local provider = {}

    function provider:load(session_id, call_options)
        Common.validate_session_id(session_id)
        local limit = max_turns(call_options)
        return with_store_connection(store, call_options, function(client)
            local rows = Common.query(
                client,
                [[
                    SELECT user_message::text AS user_json,
                           assistant_message::text AS assistant_json
                    FROM (
                        SELECT turn_index, user_message, assistant_message
                        FROM ]] .. store.turns .. [[
                        WHERE session_id = $1
                        ORDER BY turn_index DESC
                        LIMIT $2
                    ) retained
                    ORDER BY turn_index ASC
                ]],
                session_id,
                limit
            )
            local messages = {}
            for index, row in ipairs(rows) do
                local user_message = JSON.decode(row.user_json)
                local assistant_message = JSON.decode(row.assistant_json)
                Common.validate_message(user_message, "user")
                Common.validate_message(assistant_message, "assistant")
                messages[#messages + 1] = user_message
                messages[#messages + 1] = assistant_message
                if index > limit then
                    error("PostgreSQL SessionStore returned too many turns", 2)
                end
            end
            return messages
        end)
    end

    function provider:append_turn(
        session_id,
        user_message,
        assistant_message,
        call_options,
        tool_messages
    )
        Common.validate_session_id(session_id)
        local limit = max_turns(call_options)
        local key = validate_idempotency_key(call_options)
        Common.validate_message(user_message, "user")
        Common.validate_message(assistant_message, "assistant")
        local stored_assistant = {}
        for name, value in pairs(assistant_message) do
            if name ~= "_aither_tool_messages" then
                stored_assistant[name] = value
            end
        end
        if tool_messages ~= nil then
            if type(tool_messages) ~= "table" then
                error("PostgreSQL SessionStore tool messages must be an array", 2)
            end
            local count = 0
            local maximum_index = 0
            for index in pairs(tool_messages) do
                if type(index) ~= "number"
                    or index % 1 ~= 0
                    or index < 1 then
                    error("PostgreSQL SessionStore tool messages must be a dense array", 2)
                end
                count = count + 1
                maximum_index = math.max(maximum_index, index)
            end
            if count ~= maximum_index then
                error("PostgreSQL SessionStore tool messages must be a dense array", 2)
            end
            if count > 0 then
                stored_assistant._aither_tool_messages = tool_messages
                for _, message in ipairs(tool_messages) do
                    if type(message) ~= "table"
                        or (message.role ~= "assistant" and message.role ~= "tool") then
                        error("PostgreSQL SessionStore received an invalid tool message", 2)
                    end
                    Common.validate_message(message, message.role)
                end
            end
        end

        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                Common.query(
                    client,
                    "INSERT INTO " .. store.sessions .. " (session_id) "
                        .. "VALUES ($1) ON CONFLICT (session_id) DO NOTHING",
                    session_id
                )
                local sessions = Common.query(
                    client,
                    "SELECT next_turn_index FROM " .. store.sessions
                        .. " WHERE session_id = $1 FOR UPDATE",
                    session_id
                )
                local turn_index = sessions[1]
                    and tonumber(sessions[1].next_turn_index)
                if not turn_index then
                    error("PostgreSQL SessionStore could not allocate a turn index", 0)
                end

                if key then
                    local inserted = Common.query(
                        client,
                        "INSERT INTO " .. store.keys
                            .. " (session_id, idempotency_key) VALUES ($1, $2) "
                            .. "ON CONFLICT (session_id, idempotency_key) DO NOTHING "
                            .. "RETURNING idempotency_key",
                        session_id,
                        key
                    )
                    if #inserted == 0 then
                        return true
                    end
                end

                Common.query(
                    client,
                    "INSERT INTO " .. store.turns
                        .. " (session_id, turn_index, user_message, assistant_message) "
                        .. "VALUES ($1, $2, $3::jsonb, $4::jsonb)",
                    session_id,
                    turn_index,
                    JSON.encode(user_message),
                    JSON.encode(stored_assistant)
                )
                Common.query(
                    client,
                    "UPDATE " .. store.sessions
                        .. " SET next_turn_index = next_turn_index + 1, "
                        .. "updated_at = clock_timestamp() WHERE session_id = $1",
                    session_id
                )
                Common.query(
                    client,
                    "DELETE FROM " .. store.turns
                        .. " WHERE session_id = $1 AND turn_index <= $2",
                    session_id,
                    turn_index - limit
                )
                return true
            end)
        end)
    end

    function provider:clear(session_id, call_options)
        Common.validate_session_id(session_id)
        max_turns(call_options)
        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                Common.query(
                    client,
                    "DELETE FROM " .. store.turns .. " WHERE session_id = $1",
                    session_id
                )
                return true
            end)
        end)
    end

    function provider:delete(session_id, call_options)
        Common.validate_session_id(session_id)
        max_turns(call_options)
        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                Common.query(
                    client,
                    "DELETE FROM " .. store.sessions .. " WHERE session_id = $1",
                    session_id
                )
                return true
            end)
        end)
    end

    function provider:close()
        return true
    end

    return provider
end

return PostgresSessionStore
