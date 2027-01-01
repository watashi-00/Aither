local JSON = require("aither.codecs.json")
local NativeTransport = require("aither.transport.native")
local Common = require("aither.providers.postgres.common")
local Errors = require("aither.errors")

-- Fake PostgreSQL server speaking the wire protocol over an injectable
-- transport double. Crypto primitives are the real native ones, so the
-- SCRAM and MD5 exchanges are verified on both sides.
local fake_state = {
    clock = 0,
    queries = {},
    migrations = {},
    session_keys = {},
    session_turns = {},
    session_rows = {
        { '{"role":"user","content":"stored question"}',
            '{"role":"assistant","content":"stored answer"}' }
    },
    vector_results = {
        { "doc-1", "stored document", '{"source":"test"}', "0.875" }
    },
    vector_delete_count = 0,
    vector_table_exists = true,
    vector_tombstone_table_exists = true,
    vector_tombstones = {},
    vector_scan_results = {
        { "doc-1", "stored document", '{"source":"test"}',
            "old-model", "3" },
        { "doc-2", "second document", '{}', "old-model", "3" }
    },
    fail_query = nil,
    timeouts = {},
    open_calls = {},
    tls_calls = {},
    sockets_closed = 0,
    connections_opened = 0,
    terminates = 0,
    password_messages = 0,
    startup_params = nil,
    ssl_requests = 0,
    auth_mode = "trust",
    expected_password = "never-logged",
    ssl_answer = "S",
    sasl_mechanisms = nil,
    corrupt_server_signature = false,
    channel_binding = string.rep("\1", 32),
    expected_channel_binding = string.rep("\1", 32),
    sasl_mechanism_used = nil,
    scram_proof_verified = false,
    send_notice = false,
    oversized_response = false
}

local function pack_i32(value)
    return string.char(
        math.floor(value / 16777216) % 256,
        math.floor(value / 65536) % 256,
        math.floor(value / 256) % 256,
        value % 256)
end

local function pack_i16(value)
    return string.char(math.floor(value / 256) % 256, value % 256)
end

local function unpack_i32(bytes, offset)
    local a, b, c, d = bytes:byte(offset, offset + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function unpack_i16(bytes, offset)
    local a, b = bytes:byte(offset, offset + 1)
    return a * 256 + b
end

local function to_hex(bytes)
    return (bytes:gsub(".", function(character)
        return string.format("%02x", character:byte())
    end))
end

local BASE64_ALPHABET =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
    local parts = {}
    for index = 1, #data, 3 do
        local a, b, c = data:byte(index), data:byte(index + 1), data:byte(index + 2)
        local triple = a * 65536 + (b or 0) * 256 + (c or 0)
        local function char_at(shift)
            local value = math.floor(triple / shift) % 64 + 1
            return BASE64_ALPHABET:sub(value, value)
        end
        parts[#parts + 1] = char_at(262144)
        parts[#parts + 1] = char_at(4096)
        parts[#parts + 1] = b ~= nil and char_at(64) or "="
        parts[#parts + 1] = c ~= nil and char_at(1) or "="
    end
    return table.concat(parts)
end

local base64_values = {}
for index = 1, #BASE64_ALPHABET do
    base64_values[BASE64_ALPHABET:sub(index, index)] = index - 1
end

local function base64_decode(text)
    local parts = {}
    for index = 1, #text, 4 do
        local values, padding = {}, 0
        for offset = 0, 3 do
            local character = text:sub(index + offset, index + offset)
            if character == "=" then
                padding = padding + 1
                values[offset + 1] = 0
            else
                values[offset + 1] = base64_values[character]
            end
        end
        local triple = ((values[1] * 64 + values[2]) * 64
            + values[3]) * 64 + values[4]
        parts[#parts + 1] = string.char(math.floor(triple / 65536) % 256)
        if padding < 2 then
            parts[#parts + 1] = string.char(math.floor(triple / 256) % 256)
        end
        if padding < 1 then
            parts[#parts + 1] = string.char(triple % 256)
        end
    end
    return table.concat(parts)
end

local function xor_bytes(left, right)
    local parts = {}
    for index = 1, #left do
        local a, b = left:byte(index), right:byte(index)
        local value, place = 0, 1
        for _ = 1, 8 do
            if (a % 2) ~= (b % 2) then
                value = value + place
            end
            a, b = math.floor(a / 2), math.floor(b / 2)
            place = place * 2
        end
        parts[index] = string.char(value)
    end
    return table.concat(parts)
end

local function backend_message(type_byte, payload)
    return type_byte .. pack_i32(#payload + 4) .. payload
end

local function error_response(message)
    return backend_message("E",
        "SERROR\0VERROR\0C42P01\0M" .. message
            .. "\0Dsimulated detail\0\0")
end

local function ready_message(status)
    return backend_message("Z", status or "I")
end

local function auth_ok_messages()
    return backend_message("R", pack_i32(0))
        .. backend_message("S", "server_version\0" .. "17.0\0")
        .. backend_message("K", pack_i32(4242) .. pack_i32(987654))
        .. ready_message()
end

local function row_description(columns)
    local parts = { pack_i16(#columns) }
    for _, column in ipairs(columns) do
        parts[#parts + 1] = column .. "\0"
            .. pack_i32(0) .. pack_i16(0) .. pack_i32(25)
            .. pack_i16(65535) .. pack_i32(4294967295) .. pack_i16(0)
    end
    return backend_message("T", table.concat(parts))
end

local function data_row(values, column_count)
    local parts = { pack_i16(column_count) }
    for index = 1, column_count do
        local value = values[index]
        if value == nil then
            parts[#parts + 1] = pack_i32(4294967295)
        else
            parts[#parts + 1] = pack_i32(#value) .. value
        end
    end
    return backend_message("D", table.concat(parts))
end

local function result_messages(result)
    local parts = {}
    if result.columns then
        parts[#parts + 1] = row_description(result.columns)
        for _, row in ipairs(result.rows or {}) do
            parts[#parts + 1] = data_row(row, #result.columns)
        end
    end
    parts[#parts + 1] = backend_message("C", result.tag .. "\0")
    return table.concat(parts)
end

-- Maps a statement plus text parameters to a wire result, mirroring the
-- behavior the stores rely on.
local function compute_result(statement, parameters)
    if fake_state.fail_query
        and statement:find(fake_state.fail_query, 1, true) then
        return { error = "simulated database failure" }
    end
    if statement:find("SELECT version FROM", 1, true) then
        local version = fake_state.migrations[parameters[1]]
        return {
            columns = { "version" },
            rows = version and { { tostring(version) } } or {},
            tag = "SELECT " .. (version and 1 or 0)
        }
    end
    if statement:find("INSERT INTO", 1, true)
        and statement:find("schema_migrations", 1, true) then
        fake_state.migrations[parameters[1]] = tonumber(parameters[2])
        return { tag = "INSERT 0 1" }
    end
    if statement:find("SELECT pg_advisory_xact_lock", 1, true) then
        return {
            columns = { "pg_advisory_xact_lock" },
            rows = { { "" } },
            tag = "SELECT 1"
        }
    end
    if statement:find("SELECT next_turn_index FROM", 1, true) then
        return {
            columns = { "next_turn_index" },
            rows = { { "1" } },
            tag = "SELECT 1"
        }
    end
    if statement:find("SELECT user_message::text", 1, true) then
        return {
            columns = { "user_json", "assistant_json" },
            rows = fake_state.session_rows,
            tag = "SELECT " .. #fake_state.session_rows
        }
    end
    if statement:find("INSERT INTO", 1, true)
        and statement:find("idempotency_key", 1, true)
        and statement:find("RETURNING", 1, true) then
        local key = parameters[2]
        if fake_state.session_keys[key] then
            return { columns = { "idempotency_key" }, rows = {}, tag = "INSERT 0 0" }
        end
        fake_state.session_keys[key] = true
        return {
            columns = { "idempotency_key" },
            rows = { { key } },
            tag = "INSERT 0 1"
        }
    end
    if statement:find("INSERT INTO", 1, true)
        and statement:find("user_message", 1, true) then
        fake_state.session_turns[#fake_state.session_turns + 1] = parameters
        return { tag = "INSERT 0 1" }
    end
    if statement:find("format_type", 1, true) then
        return {
            columns = { "vector_type", "tombstone_exists" },
            rows = fake_state.vector_table_exists
                and { { "vector(3)",
                    fake_state.vector_tombstone_table_exists
                        and "true" or "false" } } or {},
            tag = "SELECT " .. (fake_state.vector_table_exists and 1 or 0)
        }
    end
    if statement:find("to_regclass($1)", 1, true)
        and statement:find("tombstone_exists", 1, true) then
        return {
            columns = { "tombstone_exists" },
            rows = { {
                fake_state.vector_tombstone_table_exists
                    and "true" or "false"
            } },
            tag = "SELECT 1"
        }
    end
    if statement:find("_tombstones", 1, true)
        and statement:find("INSERT INTO", 1, true) then
        for _, id in ipairs(parameters) do
            fake_state.vector_tombstones[id] = true
        end
        return { tag = "INSERT 0 " .. #parameters }
    end
    if statement:find("_tombstones", 1, true)
        and statement:find("deleted_at <=", 1, true) then
        local cutoff = tonumber(parameters[1])
        local pruned = 0
        for id, deleted_at in pairs(fake_state.vector_tombstones) do
            if type(deleted_at) == "number"
                and deleted_at <= cutoff then
                fake_state.vector_tombstones[id] = nil
                pruned = pruned + 1
            end
        end
        return { tag = "DELETE " .. pruned }
    end
    if statement:find("_tombstones", 1, true)
        and statement:find("DELETE FROM", 1, true) then
        for _, id in ipairs(parameters) do
            fake_state.vector_tombstones[id] = nil
        end
        return { tag = "DELETE " .. #parameters }
    end
    if statement:find("SELECT document_id, document_text", 1, true)
        and statement:find("embedding_model, dimensions", 1, true) then
        -- The scan SQL is assembled from Lua long strings. Reject any
        -- Lua source leaking into the statement (an unclosed long
        -- string once swallowed the branch below it into the SQL,
        -- which only the live PostgreSQL job caught): this fake
        -- matches by substring, so it must not mirror garbage SQL.
        for _, lua_token in ipairs({
            "elseif", "table_exists", "tombstone_exists then",
            "scanned =", "local scanned"
        }) do
            assert(not statement:find(lua_token, 1, true),
                "scan SQL contains Lua source token: " .. lua_token)
        end
        local cursor = statement:find("document_id > $1", 1, true)
            and parameters[1] or nil
        local limit = tonumber(parameters[cursor and 2 or 1])
        -- Mirror the union scan: live entries and tombstones in one
        -- ID order, a tombstoned ID no longer an entry.
        local scanned = {}
        if fake_state.vector_table_exists then
            for _, row in ipairs(fake_state.vector_scan_results) do
                if not fake_state.vector_tombstones[row[1]] then
                    scanned[#scanned + 1] = {
                        row[1], row[2], row[3], row[4], row[5], "f"
                    }
                end
            end
        end
        if fake_state.vector_tombstone_table_exists then
            for id in pairs(fake_state.vector_tombstones) do
                scanned[#scanned + 1] = { id, nil, nil, nil, nil, "t" }
            end
        end
        table.sort(scanned, function(left, right)
            return left[1] < right[1]
        end)
        local rows = {}
        for _, row in ipairs(scanned) do
            if (cursor == nil or row[1] > cursor) and #rows < limit then
                rows[#rows + 1] = row
            end
        end
        return {
            columns = { "document_id", "document_text", "metadata_json",
                "embedding_model", "dimensions", "tombstone" },
            rows = rows,
            tag = "SELECT " .. #rows
        }
    end
    if statement:find("SELECT document_id, document_text", 1, true) then
        return {
            columns = { "document_id", "document_text", "metadata_json", "score" },
            rows = fake_state.vector_results,
            tag = "SELECT " .. #fake_state.vector_results
        }
    end
    if statement:find("DELETE FROM", 1, true)
        and statement:find("RETURNING document_id", 1, true) then
        local rows = {}
        for _, row in ipairs(fake_state.vector_scan_results) do
            if not fake_state.vector_tombstones[row[1]] then
                rows[#rows + 1] = { row[1] }
            end
        end
        return {
            columns = { "document_id" },
            rows = rows,
            tag = "DELETE " .. #rows
        }
    end
    if statement:find("DELETE FROM", 1, true)
        and statement:find("document_id", 1, true) then
        local deleted = 0
        for _, id in ipairs(parameters) do
            if id == "doc-1" then
                deleted = deleted + fake_state.vector_delete_count
            end
        end
        return { tag = "DELETE " .. deleted }
    end
    if statement:find("direct_table", 1, true) then
        if statement:find("INSERT", 1, true) then
            return { tag = "INSERT 0 1" }
        elseif statement:find("UPDATE", 1, true) then
            return { tag = "UPDATE 3" }
        elseif statement:find("DELETE", 1, true) then
            return { tag = "DELETE 2" }
        end
    end
    if statement:find("SELECT NULL AS missing", 1, true) then
        return {
            columns = { "missing", "present" },
            rows = { { [2] = "x" } },
            tag = "SELECT 1"
        }
    end
    if statement:find("SELECT $1", 1, true) then
        return { columns = { "value" }, rows = { { "ok" } }, tag = "SELECT 1" }
    end
    local trimmed = statement:match("^%s*(.-)%s*$")
    if trimmed == "BEGIN" then
        return { tag = "BEGIN", transaction_status = "T" }
    elseif trimmed == "COMMIT" or trimmed == "ROLLBACK" then
        return { tag = trimmed, transaction_status = "I" }
    elseif statement:find("CREATE EXTENSION", 1, true) then
        return { tag = "CREATE EXTENSION" }
    elseif statement:find("CREATE SCHEMA", 1, true) then
        return { tag = "CREATE SCHEMA" }
    elseif statement:find("CREATE TABLE", 1, true) then
        return { tag = "CREATE TABLE" }
    elseif statement:find("CREATE INDEX", 1, true) then
        return { tag = "CREATE INDEX" }
    elseif statement:find("INSERT INTO", 1, true) then
        return { tag = "INSERT 0 1" }
    elseif statement:find("UPDATE", 1, true) then
        return { tag = "UPDATE 1" }
    elseif statement:find("DELETE FROM", 1, true) then
        return { tag = "DELETE 1" }
    end
    return { tag = "OK" }
end

local function record_query(statement, parameters)
    fake_state.queries[#fake_state.queries + 1] = {
        statement = statement,
        parameters = parameters
    }
end

local function new_fake_channel()
    fake_state.connections_opened = fake_state.connections_opened + 1
    local channel = {
        queue = "",
        state = "startup",
        transaction_status = "I",
        pending_statement = nil,
        pending_result = nil,
        scram = nil
    }

    function channel:_queue(bytes)
        self.queue = self.queue .. bytes
    end

    function channel:_begin_auth()
        local mode = fake_state.auth_mode
        if mode == "trust" then
            self.state = "ready"
            self:_queue(auth_ok_messages())
        elseif mode == "cleartext" then
            self.state = "auth_cleartext"
            self:_queue(backend_message("R", pack_i32(3)))
        elseif mode == "md5" then
            self.state = "auth_md5"
            self:_queue(backend_message("R", pack_i32(5) .. "salt"))
        elseif mode == "scram" then
            self.state = "auth_sasl_initial"
            local mechanisms = fake_state.sasl_mechanisms
                or { "SCRAM-SHA-256" }
            local payload = pack_i32(10)
            for _, mechanism in ipairs(mechanisms) do
                payload = payload .. mechanism .. "\0"
            end
            self:_queue(backend_message("R", payload .. "\0"))
        elseif mode == "gss" then
            self.state = "dead"
            self:_queue(backend_message("R", pack_i32(7)))
        else
            error("unknown fake auth mode " .. tostring(mode))
        end
    end

    function channel:_auth_password(payload)
        fake_state.password_messages = fake_state.password_messages + 1
        if self.state == "auth_cleartext" then
            local password = payload:match("^[^%z]*")
            if password == fake_state.expected_password then
                self.state = "ready"
                self:_queue(auth_ok_messages())
            else
                self.state = "dead"
                self:_queue(error_response("password authentication failed"))
            end
        elseif self.state == "auth_md5" then
            local inner = to_hex(NativeTransport.md5(
                fake_state.expected_password .. fake_state.startup_params.user))
            local expected = "md5" .. to_hex(NativeTransport.md5(inner .. "salt"))
            if payload:match("^[^%z]*") == expected then
                self.state = "ready"
                self:_queue(auth_ok_messages())
            else
                self.state = "dead"
                self:_queue(error_response("password authentication failed"))
            end
        elseif self.state == "auth_sasl_initial" then
            local terminator = payload:find("\0", 1, true)
            local mechanism = payload:sub(1, terminator - 1)
            assert(mechanism == "SCRAM-SHA-256"
                or mechanism == "SCRAM-SHA-256-PLUS")
            fake_state.sasl_mechanism_used = mechanism
            local client_first = payload:sub(terminator + 5)
            local client_nonce = client_first:match("r=([^,]+)$")
            assert(client_nonce, "client-first must carry a nonce")
            local server_nonce = client_nonce .. "serverNoncePart"
            local salt = "0123456789abcdef"
            local iterations = 4096
            local server_first = "r=" .. server_nonce
                .. ",s=" .. base64_encode(salt) .. ",i=" .. iterations
            local bare_offset = client_first:find(",,n=", 1, true)
            assert(bare_offset, "client-first must carry a GS2 header")
            self.scram = {
                mechanism = mechanism,
                client_first_bare = client_first:sub(bare_offset + 2),
                server_first = server_first,
                server_nonce = server_nonce,
                salt = salt,
                iterations = iterations
            }
            self.state = "auth_sasl_final"
            self:_queue(backend_message("R", pack_i32(11) .. server_first))
        elseif self.state == "auth_sasl_final" then
            local proof = base64_decode(payload:match(",p=([^,]+)$"))
            local client_final_without_proof =
                payload:match("^(c=[^,]+,r=[^,]+),p=")
            assert(client_final_without_proof)
            local expected_binding = self.scram.mechanism
                    == "SCRAM-SHA-256-PLUS"
                and base64_encode("p=tls-server-end-point,,"
                    .. fake_state.expected_channel_binding)
                or "biws"
            if payload:match("^c=([^,]+),") ~= expected_binding then
                self.state = "dead"
                self:_queue(error_response(
                    "channel binding value does not match"))
                return
            end
            local auth_message = self.scram.client_first_bare .. ","
                .. self.scram.server_first .. ","
                .. client_final_without_proof
            local salted = NativeTransport.pbkdf2_sha256(
                fake_state.expected_password,
                self.scram.salt, self.scram.iterations, 32)
            local stored_key = NativeTransport.sha256(
                NativeTransport.hmac_sha256(salted, "Client Key"))
            local client_signature =
                NativeTransport.hmac_sha256(stored_key, auth_message)
            local recovered_client_key = xor_bytes(proof, client_signature)
            if NativeTransport.sha256(recovered_client_key) ~= stored_key then
                self.state = "dead"
                self:_queue(error_response("password authentication failed"))
                return
            end
            fake_state.scram_proof_verified = true
            local server_key = NativeTransport.hmac_sha256(salted, "Server Key")
            local server_signature =
                NativeTransport.hmac_sha256(server_key, auth_message)
            if fake_state.corrupt_server_signature then
                server_signature = string.rep("\0", 32)
            end
            self.state = "ready"
            self:_queue(backend_message("R",
                pack_i32(12) .. "v=" .. base64_encode(server_signature)))
            self:_queue(auth_ok_messages())
        end
    end

    function channel:_simple_query(statement)
        record_query(statement, {})
        if fake_state.oversized_response then
            fake_state.oversized_response = false
            self:_queue("D" .. pack_i32(64 * 1024 * 1024 + 100))
            return
        end
        if statement == "SELECT 1 AS one; SELECT 2 AS two" then
            self:_queue(result_messages({
                columns = { "one" }, rows = { { "1" } }, tag = "SELECT 1"
            }))
            self:_queue(result_messages({
                columns = { "two" }, rows = { { "2" } }, tag = "SELECT 1"
            }))
            self:_queue(ready_message(self.transaction_status))
            return
        end
        local result = compute_result(statement, {})
        if result.error then
            self:_queue(error_response(result.error))
        else
            if fake_state.send_notice then
                fake_state.send_notice = false
                self:_queue(backend_message("N",
                    "SNOTICE\0Msimulated notice\0\0"))
            end
            self:_queue(result_messages(result))
            if result.transaction_status then
                self.transaction_status = result.transaction_status
            end
        end
        self:_queue(ready_message(self.transaction_status))
    end

    function channel:send(bytes, timeout_ms)
        fake_state.timeouts[#fake_state.timeouts + 1] = timeout_ms
        local offset = 1
        while offset <= #bytes do
            if self.state == "startup" then
                local length = unpack_i32(bytes, offset)
                local code = unpack_i32(bytes, offset + 4)
                if code == 80877103 then
                    fake_state.ssl_requests = fake_state.ssl_requests + 1
                    self:_queue(fake_state.ssl_answer)
                else
                    local params = {}
                    local cursor = offset + 8
                    while cursor < offset + length do
                        local key_end = bytes:find("\0", cursor, true)
                        if key_end == cursor then
                            break
                        end
                        local value_end = bytes:find("\0", key_end + 1, true)
                        params[bytes:sub(cursor, key_end - 1)] =
                            bytes:sub(key_end + 1, value_end - 1)
                        cursor = value_end + 1
                    end
                    fake_state.startup_params = params
                    self:_begin_auth()
                end
                offset = offset + length
            else
                local type_byte = bytes:sub(offset, offset)
                local length = unpack_i32(bytes, offset + 1)
                local payload = bytes:sub(offset + 5, offset + 4 + length - 4)
                offset = offset + 1 + length
                if type_byte == "p" then
                    self:_auth_password(payload)
                elseif type_byte == "Q" then
                    self:_simple_query(payload:match("^[^%z]*"))
                elseif type_byte == "P" then
                    local name_end = payload:find("\0", 1, true)
                    local statement_end = payload:find("\0", name_end + 1, true)
                    self.pending_statement =
                        payload:sub(name_end + 1, statement_end - 1)
                    self:_queue(backend_message("1", ""))
                elseif type_byte == "B" then
                    local cursor = 1
                    cursor = payload:find("\0", cursor, true) + 1
                    cursor = payload:find("\0", cursor, true) + 1
                    local format_count = unpack_i16(payload, cursor)
                    cursor = cursor + 2 + format_count * 2
                    local parameter_count = unpack_i16(payload, cursor)
                    cursor = cursor + 2
                    local parameters = {}
                    for index = 1, parameter_count do
                        local value_length = unpack_i32(payload, cursor)
                        cursor = cursor + 4
                        if value_length == 4294967295 then
                            parameters[index] = false -- NULL marker
                        else
                            parameters[index] =
                                payload:sub(cursor, cursor + value_length - 1)
                            cursor = cursor + value_length
                        end
                    end
                    record_query(self.pending_statement, parameters)
                    self.pending_result =
                        compute_result(self.pending_statement, parameters)
                    self:_queue(backend_message("2", ""))
                elseif type_byte == "D" then
                    local result = self.pending_result
                    if result and result.columns then
                        self:_queue(row_description(result.columns))
                    else
                        self:_queue(backend_message("n", ""))
                    end
                elseif type_byte == "E" then
                    local result = self.pending_result
                    if result.error then
                        self:_queue(error_response(result.error))
                    else
                        local parts = {}
                        for _, row in ipairs(result.rows or {}) do
                            parts[#parts + 1] =
                                data_row(row, #result.columns)
                        end
                        parts[#parts + 1] =
                            backend_message("C", result.tag .. "\0")
                        self:_queue(table.concat(parts))
                    end
                elseif type_byte == "S" then
                    self.pending_statement = nil
                    self.pending_result = nil
                    self:_queue(ready_message(self.transaction_status))
                elseif type_byte == "X" then
                    fake_state.terminates = fake_state.terminates + 1
                    self.state = "dead"
                elseif type_byte == "H" then
                    -- Flush: nothing queued.
                else
                    error("fake server received unexpected message " .. type_byte)
                end
            end
        end
        return true
    end

    function channel:receive(capacity, timeout_ms)
        fake_state.timeouts[#fake_state.timeouts + 1] = timeout_ms
        if #self.queue == 0 then
            return nil
        end
        local chunk = self.queue:sub(1, capacity)
        self.queue = self.queue:sub(capacity + 1)
        return chunk
    end

    function channel:tls_channel_binding()
        if not self.tls_active then
            return nil
        end
        return fake_state.channel_binding
    end

    function channel:start_tls(host, verify, ca_file, timeout_ms)
        self.tls_active = true
        fake_state.tls_calls[#fake_state.tls_calls + 1] = {
            host = host,
            verify = verify,
            ca_file = ca_file,
            timeout_ms = timeout_ms
        }
        return true
    end

    function channel:close()
        fake_state.sockets_closed = fake_state.sockets_closed + 1
        return true
    end

    return channel
end

local fake_transport = {
    monotonic_ms = function()
        fake_state.clock = fake_state.clock + 1
        return fake_state.clock
    end,
    open_tcp = function(
        host, port, timeout_ms, total_timeout_ms, cancel_token
    )
        fake_state.open_calls[#fake_state.open_calls + 1] = {
            host = host,
            port = port,
            timeout_ms = timeout_ms,
            total_timeout_ms = total_timeout_ms,
            cancel_token = cancel_token
        }
        return new_fake_channel()
    end,
    sha256 = NativeTransport.sha256,
    md5 = NativeTransport.md5,
    hmac_sha256 = NativeTransport.hmac_sha256,
    pbkdf2_sha256 = NativeTransport.pbkdf2_sha256,
    random_bytes = NativeTransport.random_bytes
}
Common._set_transport_for_tests(fake_transport)

local SessionStore = require("aither.providers.postgres.session_store")
local VectorStore = require("aither.providers.postgres.vector_store")

local connection_options = {
    database = "aither_test",
    user = "aither_test",
    password = "never-logged",
    schema = "custom_schema"
}
local session_store = SessionStore.new(connection_options)
local loaded = session_store:load("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
assert(#loaded == 2)
assert(loaded[1].content == "stored question")
assert(loaded[2].content == "stored answer")
assert(fake_state.startup_params.user == "aither_test")
assert(fake_state.startup_params.database == "aither_test")
assert(fake_state.startup_params.application_name == "aither")
assert(fake_state.open_calls[1].host == "127.0.0.1")
assert(fake_state.open_calls[1].port == 5432)
assert(fake_state.open_calls[1].timeout_ms == 250)
assert(fake_state.timeouts[1] == 250)

local user_message = { role = "user", content = "new question" }
local assistant_message = { role = "assistant", content = "new answer" }
assert(session_store:append_turn("session-123", user_message, assistant_message, {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4,
    idempotency_key = "turn-key-1"
}) == true)
local turn_count_after_first_write = #fake_state.session_turns
assert(turn_count_after_first_write == 1)
assert(session_store:append_turn("session-123", user_message, assistant_message, {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4,
    idempotency_key = "turn-key-1"
}) == true)
assert(#fake_state.session_turns == turn_count_after_first_write)
local tool_messages = {
    {
        role = "assistant",
        content = "",
        tool_calls = {
            { id = "call-1", name = "lookup", arguments = {} }
        }
    },
    { role = "tool", content = "tool result", tool_call_id = "call-1" }
}
assert(session_store:append_turn(
    "session-123",
    user_message,
    assistant_message,
    {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4,
        idempotency_key = "turn-key-2"
    },
    tool_messages
) == true)
local persisted_assistant = JSON.decode(
    fake_state.session_turns[#fake_state.session_turns][4]
)
assert(#persisted_assistant._aither_tool_messages == 2)

-- Migrations run once per component; later connections only check the
-- recorded version.
local session_table_creates = 0
for _, query in ipairs(fake_state.queries) do
    if query.statement:find(
        'CREATE TABLE IF NOT EXISTS "custom_schema"."aitheron_sessions"',
        1, true) then
        session_table_creates = session_table_creates + 1
    end
end
assert(session_table_creates == 1)

session_store:clear("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
local cleared_turns
for _, query in ipairs(fake_state.queries) do
    if query.statement:find("DELETE FROM", 1, true)
        and query.statement:find("aitheron_session_turns", 1, true) then
        cleared_turns = query
    end
    assert(not query.statement:find("DELETE FROM", 1, true)
        or not query.statement:find("aitheron_session_turn_keys", 1, true))
end
assert(cleared_turns ~= nil)
assert(session_store:delete("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
}) == true)
assert(session_store:close() == true)

local vector_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "embeddings",
    dimensions = 3
})
assert(vector_store:upsert({
    {
        document = {
            id = "doc-1",
            text = "stored document",
            metadata = { source = "test" }
        },
        vector = { 1, 0, 0 },
        model = "embedding-model",
        dimensions = 3
    }
}, {
    timeout = 0.25,
    total_timeout = 4
}) == true)

local native_transport = package.loaded["aither.transport.native"]
package.loaded["aither.transport.native"] = {
    cancel_token_cancelled = function() return false end
}
local search_results = vector_store:search({ 1, 0, 0 }, {
    limit = 3,
    model = "embedding-model",
    dimensions = 3,
    timeout = 0.25,
    total_timeout = 4,
    _aither_cancel_token = 55
})
-- The reserved cancel token is attached to the PostgreSQL socket.
assert(fake_state.open_calls[#fake_state.open_calls].cancel_token == 55)
package.loaded["aither.transport.native"] = native_transport
assert(#search_results == 1)
assert(search_results[1].document.id == "doc-1")
assert(search_results[1].document.metadata.source == "test")
assert(search_results[1].score == 0.875)
assert(vector_store.dimensions == 3)
assert(vector_store.supports_min_score == true)
-- min_score is pushed into the filtered CTE as an inclusive score
-- condition with a bind parameter, composing with the metadata
-- filter, so below-threshold rows never consume a LIMIT slot.
local queries_before_threshold = #fake_state.queries
local threshold_results = vector_store:search({ 1, 0, 0 }, {
    limit = 3,
    model = "embedding-model",
    dimensions = 3,
    filter = { source = "test" },
    min_score = 0.875,
    timeout = 0.25,
    total_timeout = 4
})
assert(#threshold_results == 1)
local threshold_query
for index = queries_before_threshold + 1, #fake_state.queries do
    local query = fake_state.queries[index]
    if query.statement:find("WITH filtered_documents", 1, true) then
        threshold_query = query
    end
end
assert(threshold_query ~= nil)
assert(threshold_query.statement:find(
    "AND 1 - (embedding <=> $1::vector) >= $6::double precision",
    1, true), threshold_query.statement)
assert(threshold_query.statement:find("metadata @> $5::jsonb", 1, true))
assert(threshold_query.parameters[6] == "0.875")
local bad_min_score_ok, bad_min_score_error = pcall(function()
    vector_store:search({ 1, 0, 0 }, {
        limit = 1, model = "embedding-model", dimensions = 3,
        min_score = math.huge
    })
end)
assert(not bad_min_score_ok)
assert(tostring(bad_min_score_error):find(
    "min_score must be a finite number", 1, true))
local scan_page = vector_store:scan_entries({
    limit = 1,
    timeout = 0.25,
    total_timeout = 4
})
assert(#scan_page.entries == 1)
assert(scan_page.entries[1].document.id == "doc-1")
assert(scan_page.entries[1].document.text == "stored document")
assert(scan_page.entries[1].document.metadata.source == "test")
assert(scan_page.entries[1].model == "old-model")
assert(scan_page.entries[1].dimensions == 3)
assert(scan_page.next_cursor == "doc-1")
scan_page = vector_store:scan_entries({
    limit = 1,
    cursor = scan_page.next_cursor,
    timeout = 0.25,
    total_timeout = 4
})
assert(#scan_page.entries == 1)
assert(scan_page.entries[1].document.id == "doc-2")
assert(scan_page.next_cursor == nil)

fake_state.vector_delete_count = 1
assert(vector_store:delete({ "doc-1", "missing" }, {
    timeout = 0.25,
    total_timeout = 4
}) == 1)
-- The delete recorded a tombstone for both IDs, present or not, so a
-- source migration rerun skips them instead of resurrecting doc-1;
-- the scan pages entries and tombstones in one ID order.
assert(fake_state.vector_tombstones["doc-1"] == true)
assert(fake_state.vector_tombstones["missing"] == true)
local tombstone_page = vector_store:scan_entries({
    limit = 2, timeout = 0.25, total_timeout = 4
})
assert(#tombstone_page.entries == 1)
assert(tombstone_page.entries[1].document.id == "doc-2")
assert(#tombstone_page.tombstoned_ids == 1)
assert(tombstone_page.tombstoned_ids[1] == "doc-1")
assert(tombstone_page.next_cursor == "doc-2")
tombstone_page = vector_store:scan_entries({
    limit = 2, cursor = tombstone_page.next_cursor,
    timeout = 0.25, total_timeout = 4
})
assert(#tombstone_page.entries == 0)
assert(#tombstone_page.tombstoned_ids == 1)
assert(tombstone_page.tombstoned_ids[1] == "missing")
assert(tombstone_page.next_cursor == nil)
-- An explicit upsert clears the tombstone for that ID only.
assert(vector_store:upsert({
    {
        document = {
            id = "doc-1",
            text = "stored document",
            metadata = { source = "test" }
        },
        vector = { 1, 0, 0 },
        model = "embedding-model",
        dimensions = 3
    }
}, { timeout = 0.25, total_timeout = 4 }) == true)
assert(fake_state.vector_tombstones["doc-1"] == nil)
assert(fake_state.vector_tombstones["missing"] == true)
local large_delete_ids = {}
for index = 1, 1001 do
    large_delete_ids[index] = "missing-" .. index
end
assert(vector_store:delete(large_delete_ids, {
    timeout = 0.25,
    total_timeout = 4
}) == 0)
-- Pruning removes only tombstones older than the retention window;
-- deleted_at is always recorded, so nothing is backfilled.
fake_state.vector_tombstones = {
    ["old-id"] = 1000,
    ["fresh-id"] = 9999999999
}
local prune_result = vector_store:prune_tombstones({
    retention_seconds = 100,
    now_epoch_seconds = 2000,
    timeout = 0.25,
    total_timeout = 4
})
assert(prune_result.pruned == 1 and prune_result.backfilled == 0)
assert(fake_state.vector_tombstones["old-id"] == nil)
assert(fake_state.vector_tombstones["fresh-id"] == 9999999999)
assert(vector_store:close() == true)

local idempotency_query
local vector_search_query
local vector_index_query
local vector_model_index_query
local tombstone_index_query
local vector_delete_queries = 0
for _, query in ipairs(fake_state.queries) do
    if query.statement:find("RETURNING idempotency_key", 1, true)
        and query.parameters[2] == "turn-key-1" then
        idempotency_query = query
    end
    if query.statement:find("WITH filtered_documents", 1, true) then
        vector_search_query = query
    end
    if query.statement:find("CREATE INDEX IF NOT EXISTS", 1, true) then
        if query.statement:find("_tombstones_deleted_idx", 1, true) then
            tombstone_index_query = query
        elseif query.statement:find("_model_idx", 1, true) then
            vector_model_index_query = query
        else
            vector_index_query = query
        end
    end
    if query.statement:find("DELETE FROM", 1, true)
        and query.statement:find("document_id", 1, true)
        and not query.statement:find("_tombstones", 1, true) then
        vector_delete_queries = vector_delete_queries + 1
        if query.parameters[1] == "doc-1" then
            assert(query.statement:find("IN %(%$1, %$2%)"))
            assert(query.parameters[2] == "missing")
        else
            assert(#query.parameters == 1000 or #query.parameters == 1)
        end
    end
end
assert(idempotency_query ~= nil)
assert(idempotency_query.parameters[1] == "session-123")
assert(idempotency_query.parameters[2] == "turn-key-1")
assert(vector_search_query ~= nil)
assert(vector_search_query.parameters[2] == "embedding-model")
assert(vector_search_query.parameters[3] == "3")
assert(vector_delete_queries == 3)
assert(vector_search_query.statement:find(
    "WITH filtered_documents AS MATERIALIZED",
    1,
    true
))
assert(vector_search_query.statement:find("WHERE embedding_model = $2", 1, true))
assert(vector_index_query ~= nil)
assert(vector_index_query.statement:find(
    'CREATE INDEX IF NOT EXISTS "custom_schema".',
    1,
    true
) == nil)
assert(vector_index_query.statement:find(
    'ON "custom_schema"."embeddings"',
    1,
    true
) ~= nil)
assert(tombstone_index_query ~= nil)
assert(tombstone_index_query.statement:find(
    "(deleted_at)", 1, true))
assert(vector_model_index_query ~= nil)
assert(vector_model_index_query.statement:find(
    "(embedding_model, dimensions)",
    1,
    true
))
assert(fake_state.sockets_closed > 0)
assert(fake_state.terminates > 0)

-- SDK numbers cross the host boundary as doubles, so integer options
-- arrive in Lua as floats (3.0, not 3). The stores must normalize them
-- before they reach SQL text, migration component names, type-name
-- comparisons, bind parameters, or the transport port. A real
-- PostgreSQL rejects vector(768.0) with SQLSTATE 22P02.
local float_queries_before = #fake_state.queries
local float_vector_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "embeddings_float",
    port = 5433.0,
    dimensions = 3.0
})
assert(float_vector_store:upsert({
    {
        document = {
            id = "doc-float",
            text = "stored through float options",
            metadata = { source = "test" }
        },
        vector = { 1, 0, 0 },
        model = "embedding-model",
        dimensions = 3.0
    }
}, {
    timeout = 0.25,
    total_timeout = 4
}) == true)
local float_results = float_vector_store:search({ 1, 0, 0 }, {
    limit = 3.0,
    model = "embedding-model",
    dimensions = 3.0,
    timeout = 0.25,
    total_timeout = 4
})
assert(#float_results == 1)
local float_ddl
local float_component
local float_insert
local float_search
for index = float_queries_before + 1, #fake_state.queries do
    local query = fake_state.queries[index]
    assert(not query.statement:find("3%.0"),
        "float dimensions leaked into SQL text: " .. query.statement)
    for _, parameter in ipairs(query.parameters) do
        assert(parameter ~= "3.0",
            "float dimensions leaked into a bind parameter")
    end
    if query.statement:find("CREATE TABLE", 1, true)
        and query.statement:find("embeddings_float", 1, true)
        and not query.statement:find("_tombstones", 1, true) then
        float_ddl = query.statement
    end
    if query.parameters[1] == "vectors:embeddings_float:3" then
        float_component = query.parameters[1]
    end
    if query.statement:find("INSERT INTO", 1, true)
        and query.statement:find("embeddings_float", 1, true)
        and not query.statement:find("_tombstones", 1, true) then
        float_insert = query
    end
    if query.statement:find("SELECT document_id, document_text", 1, true) then
        float_search = query
    end
end
assert(float_ddl ~= nil)
assert(float_ddl:find("vector(3)", 1, true))
assert(float_ddl:find("dimensions = 3)", 1, true))
assert(float_component == "vectors:embeddings_float:3")
assert(float_insert ~= nil and float_insert.parameters[5] == "3")
assert(float_search ~= nil and float_search.parameters[3] == "3")
assert(float_search.parameters[4] == "3")
local float_open = fake_state.open_calls[#fake_state.open_calls]
assert(float_open.port == 5433)
assert(math.type(float_open.port) == "integer")

local float_session_store = SessionStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    port = 5434.0
})
assert(#float_session_store:load("session-123", {
    max_turns = 2.0,
    timeout = 0.25,
    total_timeout = 4
}) == 2)
float_open = fake_state.open_calls[#fake_state.open_calls]
assert(float_open.port == 5434)
assert(math.type(float_open.port) == "integer")
local float_load_query
for _, query in ipairs(fake_state.queries) do
    if query.statement:find("SELECT user_message::text", 1, true) then
        float_load_query = query
    end
end
assert(float_load_query ~= nil and float_load_query.parameters[2] == "2")

-- TLS: ssl = true sends SSLRequest and upgrades with verification on by
-- default; ssl_verify = false and ssl_ca_file pass through to start_tls.
local tls_store = SessionStore.new({
    database = "aither_test",
    user = "aither_test",
    host = "postgres.example.test",
    ssl = true
})
tls_store:load("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
})
assert(fake_state.ssl_requests == 1)
local tls_call = fake_state.tls_calls[#fake_state.tls_calls]
assert(tls_call.host == "postgres.example.test")
assert(tls_call.verify == true)
assert(tls_call.ca_file == nil)
assert(tls_call.timeout_ms == 250)

local direct_options = {
    database = "aither_test",
    user = "aither_test",
    password = "never-logged"
}
local direct_call = { timeout = 0.25, total_timeout = 4 }

Common.with_connection({
    database = "aither_test",
    user = "aither_test",
    host = "postgres.example.test",
    ssl = true,
    ssl_verify = false,
    ssl_ca_file = "/tmp/ca.pem"
}, direct_call, function(client)
    assert(client:query("SELECT $1", "x")[1].value == "ok")
end)
tls_call = fake_state.tls_calls[#fake_state.tls_calls]
assert(tls_call.verify == false)
assert(tls_call.ca_file == "/tmp/ca.pem")

-- ssl = true against a server without TLS is a clear error and never
-- falls back to plaintext startup.
fake_state.ssl_answer = "N"
local tls_refused_ok, tls_refused_error = pcall(function()
    Common.with_connection({
        database = "aither_test",
        user = "aither_test",
        ssl = true
    }, direct_call, function() end)
end)
assert(not tls_refused_ok)
assert(tostring(tls_refused_error):find("does not support TLS", 1, true))
fake_state.ssl_answer = "S"

-- Authentication mechanisms. Cleartext and MD5 run over TLS; SCRAM
-- also works on a plaintext channel.
for _, mode in ipairs({ "cleartext", "md5" }) do
    fake_state.auth_mode = mode
    Common.with_connection({
        database = "aither_test",
        user = "aither_test",
        password = "never-logged",
        ssl = true
    }, direct_call, function(client)
        assert(client:query("SELECT $1", "x")[1].value == "ok")
    end)
end
fake_state.auth_mode = "scram"
Common.with_connection(direct_options, direct_call, function(client)
    assert(client:query("SELECT $1", "x")[1].value == "ok")
end)
assert(fake_state.scram_proof_verified)
assert(fake_state.sasl_mechanism_used == "SCRAM-SHA-256")
fake_state.auth_mode = "trust"

-- Cleartext and MD5 without TLS are refused before any password
-- material is sent.
for _, mode in ipairs({ "cleartext", "md5" }) do
    fake_state.auth_mode = mode
    local messages_before = fake_state.password_messages
    local refused_ok, refused_error = pcall(function()
        Common.with_connection(direct_options, direct_call, function() end)
    end)
    assert(not refused_ok)
    assert(tostring(refused_error):find(
        "without TLS; refusing to send password material", 1, true))
    assert(tostring(refused_error):find("ssl = true", 1, true))
    assert(fake_state.password_messages == messages_before)
end
fake_state.auth_mode = "trust"

-- SCRAM-SHA-256-PLUS is preferred over TLS when offered, with the
-- tls-server-end-point binding verified by the fake server. A binding
-- value that does not match the server certificate fails startup.
fake_state.auth_mode = "scram"
fake_state.sasl_mechanisms = { "SCRAM-SHA-256-PLUS", "SCRAM-SHA-256" }
local tls_scram_options = {
    database = "aither_test",
    user = "aither_test",
    password = "never-logged",
    ssl = true
}
Common.with_connection(tls_scram_options, direct_call, function(client)
    assert(client:query("SELECT $1", "x")[1].value == "ok")
end)
assert(fake_state.sasl_mechanism_used == "SCRAM-SHA-256-PLUS")

fake_state.channel_binding = string.rep("\2", 32)
local tampered_ok, tampered_error = pcall(function()
    Common.with_connection(tls_scram_options, direct_call, function() end)
end)
assert(not tampered_ok)
assert(tostring(tampered_error):find(
    "channel binding value does not match", 1, true))
fake_state.channel_binding = fake_state.expected_channel_binding

-- Over TLS with only plain SCRAM offered, authentication still works
-- without channel binding.
fake_state.sasl_mechanisms = { "SCRAM-SHA-256" }
Common.with_connection(tls_scram_options, direct_call, function(client)
    assert(client:query("SELECT $1", "x")[1].value == "ok")
end)
assert(fake_state.sasl_mechanism_used == "SCRAM-SHA-256")
fake_state.sasl_mechanisms = nil
fake_state.auth_mode = "trust"

-- A store operation over SCRAM end to end.
fake_state.auth_mode = "scram"
assert(#session_store:load("session-123", {
    max_turns = 2,
    timeout = 0.25,
    total_timeout = 4
}) == 2)
fake_state.auth_mode = "trust"

-- Wrong password surfaces the server error without the password.
fake_state.auth_mode = "cleartext"
local wrong_ok, wrong_error = pcall(function()
    Common.with_connection({
        database = "aither_test",
        user = "aither_test",
        password = "wrong-password-value",
        ssl = true
    }, direct_call, function() end)
end)
assert(not wrong_ok)
assert(tostring(wrong_error):find("password authentication failed", 1, true))
assert(not tostring(wrong_error):find("wrong-password-value", 1, true))

-- No configured password when the server asks for one.
local password_messages_before = fake_state.password_messages
local missing_ok, missing_error = pcall(function()
    Common.with_connection({
        database = "aither_test",
        user = "aither_test",
        ssl = true
    }, direct_call, function() end)
end)
assert(not missing_ok)
assert(tostring(missing_error):find("no password is configured", 1, true))
assert(fake_state.password_messages == password_messages_before)
fake_state.auth_mode = "trust"

-- Unsupported authentication method and SASL without SCRAM-SHA-256.
fake_state.auth_mode = "gss"
local gss_ok, gss_error = pcall(function()
    Common.with_connection(direct_options, direct_call, function() end)
end)
assert(not gss_ok)
assert(tostring(gss_error):find("unsupported PostgreSQL authentication", 1, true))

fake_state.auth_mode = "scram"
fake_state.sasl_mechanisms = { "SCRAM-SHA-256-PLUS" }
local plus_ok, plus_error = pcall(function()
    Common.with_connection(direct_options, direct_call, function() end)
end)
assert(not plus_ok)
assert(tostring(plus_error):find("does not offer", 1, true))
assert(tostring(plus_error):find(
    "SCRAM-SHA-256-PLUS requires ssl = true", 1, true))
fake_state.sasl_mechanisms = nil

-- A forged SCRAM server signature is rejected.
fake_state.corrupt_server_signature = true
local forged_ok, forged_error = pcall(function()
    Common.with_connection(direct_options, direct_call, function() end)
end)
assert(not forged_ok)
assert(tostring(forged_error):find("server signature verification failed", 1, true))
fake_state.corrupt_server_signature = false
fake_state.auth_mode = "trust"

-- Wire-level query behavior: parameter encoding, NULL fields, affected
-- rows, multi-statement simple queries, notices, and error draining.
Common.with_connection(direct_options, direct_call, function(client)
    local rows = client:query(
        "SELECT $1, $2, $3, $4, $5, $6",
        "text", 42.0, 0.1, true, nil, false)
    assert(rows[1].value == "ok")
    assert(rows.affected_rows == 1)
    local recorded = fake_state.queries[#fake_state.queries]
    assert(recorded.parameters[1] == "text")
    assert(recorded.parameters[2] == "42")
    assert(tonumber(recorded.parameters[3]) == 0.1)
    assert(recorded.parameters[4] == "true")
    assert(recorded.parameters[5] == false) -- NULL marker in the fake
    assert(recorded.parameters[6] == "false")

    local null_rows = client:query("SELECT NULL AS missing, 'x' AS present")
    assert(null_rows[1].missing == nil)
    assert(null_rows[1].present == "x")

    assert(client:query(
        "INSERT INTO direct_table VALUES ($1)", "x").affected_rows == 1)
    assert(client:query(
        "UPDATE direct_table SET value = $1", "x").affected_rows == 3)
    assert(client:query(
        "DELETE FROM direct_table WHERE id = $1", "x").affected_rows == 2)

    local multi = client:query("SELECT 1 AS one; SELECT 2 AS two")
    assert(#multi == 1)
    assert(multi[1].two == "2")
    assert(multi.affected_rows == 1)

    fake_state.send_notice = true
    assert(client:query("SELECT NULL AS missing, 'x' AS present")[1].present
        == "x")

    -- A server error is drained to ReadyForQuery; the connection stays
    -- usable and the error carries severity, SQLSTATE, and detail
    -- without leaking the parameter value.
    fake_state.fail_query = "SELECT $1"
    local failed_rows, failed_error =
        client:query("SELECT $1", "secret-parameter-value")
    assert(failed_rows == nil)
    assert(failed_error:find("ERROR: simulated database failure", 1, true))
    assert(failed_error:find("42P01", 1, true))
    assert(failed_error:find("simulated detail", 1, true))
    assert(not failed_error:find("secret-parameter-value", 1, true))
    fake_state.fail_query = nil
    assert(client:query("SELECT $1", "x")[1].value == "ok")

    -- Rollback on callback error and on server error inside a transaction.
    local rollback_ok, rollback_error = pcall(function()
        Common.transaction(client, function()
            error("boom", 0)
        end)
    end)
    assert(not rollback_ok)
    assert(tostring(rollback_error):find("boom", 1, true))
    assert(fake_state.queries[#fake_state.queries].statement == "ROLLBACK")

    fake_state.fail_query = "SELECT $1"
    local tx_ok, tx_error = pcall(function()
        Common.transaction(client, function()
            Common.query(client, "SELECT $1", "x")
        end)
    end)
    assert(not tx_ok)
    assert(tostring(tx_error):find("simulated database failure", 1, true))
    assert(fake_state.queries[#fake_state.queries].statement == "ROLLBACK")
    fake_state.fail_query = nil
end)

-- An oversized declared server message is rejected before reading it.
Common.with_connection(direct_options, direct_call, function(client)
    fake_state.oversized_response = true
    local rows, query_error = client:query("SELECT NULL AS missing, 'x' AS present")
    assert(rows == nil)
    assert(query_error:find("exceeds the maximum", 1, true))
end)

local dimension_ok, dimension_error = pcall(function()
    VectorStore.new({
        database = "aither_test",
        user = "aither_test",
        dimensions = 2001
    })
end)
assert(not dimension_ok)
assert(tostring(dimension_error):find("must not exceed", 1, true))

local mismatch_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "dimension_mismatch",
    dimensions = 4
})
local mismatch_ok, mismatch_error = pcall(function()
    mismatch_store:search({ 1, 0, 0, 0 }, {
        limit = 1,
        model = "embedding-model",
        dimensions = 4,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not mismatch_ok)
assert(tostring(mismatch_error):find("different embedding dimension", 1, true))

local zero_vector_ok, zero_vector_error = pcall(function()
    vector_store:upsert({
        {
            document = { id = "zero", text = "zero vector" },
            vector = { 0, 0, 0 },
            model = "embedding-model",
            dimensions = 3
        }
    }, {
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not zero_vector_ok)
assert(tostring(zero_vector_error):find("zero vectors", 1, true))

fake_state.fail_query = "SELECT user_message::text"
local failure_ok, failure = pcall(function()
    session_store:load("session-123", {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not failure_ok)
assert(tostring(failure):find("simulated database failure", 1, true))
fake_state.fail_query = nil

local migrations_before_failure = fake_state.sockets_closed
local migration_store = SessionStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    sessions_table = "migration_sessions",
    turns_table = "migration_turns",
    turn_keys_table = "migration_keys"
})
fake_state.fail_query = 'CREATE TABLE IF NOT EXISTS "custom_schema"."migration_sessions"'
local migration_ok, migration_error = pcall(function()
    migration_store:load("session-123", {
        max_turns = 2,
        timeout = 0.25,
        total_timeout = 4
    })
end)
assert(not migration_ok)
assert(tostring(migration_error):find("simulated database failure", 1, true))
assert(fake_state.sockets_closed == migrations_before_failure + 1)
fake_state.fail_query = nil

local timeout_store = SessionStore.new(connection_options)
fake_state.clock = 0
fake_state.timeouts = {}
local timeout_ok, timeout_error = pcall(function()
    timeout_store:load("session-123", {
        max_turns = 2,
        timeout = 1,
        total_timeout = 0.002
    })
end)
assert(not timeout_ok)
assert(tostring(timeout_error):find("total timeout exceeded", 1, true))


-- Scanning a table that does not exist fails explicitly and does not
-- provision extension, schema, table, or indexes as a side effect.
fake_state.vector_table_exists = false
fake_state.vector_tombstone_table_exists = false
local queries_before_scan = #fake_state.queries
local missing_scan_store = VectorStore.new({
    database = "aither_test",
    user = "aither_test",
    schema = "custom_schema",
    table_name = "never_created",
    dimensions = 3
})
local missing_scan_ok, missing_scan_error = pcall(function()
    return missing_scan_store:scan_entries({ limit = 1 })
end)
assert(not missing_scan_ok)
assert(tostring(missing_scan_error):find("does not exist", 1, true),
    tostring(missing_scan_error))
for index = queries_before_scan + 1, #fake_state.queries do
    local statement = fake_state.queries[index].statement
    assert(not statement:find("CREATE", 1, true),
        "scan must not provision schema: " .. statement)
end
local missing_page = missing_scan_store:scan_entries({
    limit = 1, allow_missing = true
})
assert(#missing_page.entries == 0)
assert(#missing_page.tombstoned_ids == 0)
-- A dropped document table with tombstones left behind still scans
-- as tombstones under allow_missing, so a migration snapshot sees
-- the deleted IDs instead of re-adding them.
fake_state.vector_tombstone_table_exists = true
fake_state.vector_tombstones = { ["gone-1"] = true }
local tombstone_only_page = missing_scan_store:scan_entries({
    limit = 10, allow_missing = true
})
assert(#tombstone_only_page.entries == 0)
assert(#tombstone_only_page.tombstoned_ids == 1)
assert(tombstone_only_page.tombstoned_ids[1] == "gone-1")
fake_state.vector_tombstones = {}
fake_state.vector_table_exists = true
assert(missing_scan_store:close() == true)

-- Every opened channel was closed exactly once.
assert(fake_state.sockets_closed == fake_state.connections_opened)

-- Store failures carry the persistence_failed registry code so SDK
-- hosts branch on the persistence category (#357), for a failed
-- query and for a failed connection alike.
fake_state.fail_query = "SELECT $1"
local persistence_ok, persistence_error = pcall(function()
    Common.with_connection(direct_options, direct_call, function(client)
        Common.query(client, "SELECT $1", "x")
    end)
end)
assert(not persistence_ok)
assert(Errors.is(persistence_error, "persistence_failed"))
assert(persistence_error.retryable == true)
fake_state.fail_query = nil

local refusing_transport = {
    monotonic_ms = fake_transport.monotonic_ms,
    open_tcp = function()
        error("connection failed", 0)
    end,
    sha256 = NativeTransport.sha256,
    md5 = NativeTransport.md5,
    hmac_sha256 = NativeTransport.hmac_sha256,
    pbkdf2_sha256 = NativeTransport.pbkdf2_sha256,
    random_bytes = NativeTransport.random_bytes
}
Common._set_transport_for_tests(refusing_transport)
local connect_ok, connect_error = pcall(function()
    Common.with_connection(direct_options, direct_call, function() end)
end)
Common._set_transport_for_tests(fake_transport)
assert(not connect_ok)
assert(Errors.is(connect_error, "persistence_failed"))
assert(connect_error.retryable == true)
assert(tostring(connect_error):find(
    "PostgreSQL connection failed", 1, true))

print("PostgreSQL store adapter tests passed")
