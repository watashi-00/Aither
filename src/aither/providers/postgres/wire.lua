-- First-party PostgreSQL wire protocol client.
--
-- Speaks the frontend/backend protocol directly over the native transport
-- channel (NativeTransport.open_tcp), so the PostgreSQL stores need no
-- external Lua packages. TLS upgrades go through channel:start_tls, which
-- reuses the same native TLS stack as the rest of the runtime.
--
-- Supported authentication: trust (AuthenticationOk), cleartext password
-- and MD5 password over TLS only, and SASL SCRAM-SHA-256 with server
-- signature verification, preferring SCRAM-SHA-256-PLUS channel binding
-- when TLS is active and the server offers it. Cleartext and MD5 are
-- refused on a plaintext channel so a server, or anything impersonating
-- one, cannot collect the password or an offline-attackable MD5 response.
-- Queries without parameters use the simple query protocol; queries with
-- parameters use the extended protocol with text-format parameters and
-- text-format results. Row fields are returned as strings, SQL NULL is an
-- absent field, and CommandComplete row counts surface as affected_rows.

local Wire = {}

-- Defensive cap on a single backend message payload. A server declaring a
-- larger message is rejected before any payload bytes are read, so a
-- hostile or broken peer cannot force an unbounded allocation.
Wire.MAX_MESSAGE_BYTES = 64 * 1024 * 1024

local MAX_SASL_ITERATIONS = 1000000
local RECEIVE_CHUNK_BYTES = 65536
local PROTOCOL_VERSION = 196608 -- 3.0
local SSL_REQUEST_CODE = 80877103

local function pack_i32(value)
    return string.char(
        math.floor(value / 16777216) % 256,
        math.floor(value / 65536) % 256,
        math.floor(value / 256) % 256,
        value % 256
    )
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
        local a = data:byte(index)
        local b = data:byte(index + 1)
        local c = data:byte(index + 2)
        local triple = a * 65536 + (b or 0) * 256 + (c or 0)
        parts[#parts + 1] = BASE64_ALPHABET:sub(
            math.floor(triple / 262144) % 64 + 1,
            math.floor(triple / 262144) % 64 + 1)
        parts[#parts + 1] = BASE64_ALPHABET:sub(
            math.floor(triple / 4096) % 64 + 1,
            math.floor(triple / 4096) % 64 + 1)
        parts[#parts + 1] = b ~= nil and BASE64_ALPHABET:sub(
            math.floor(triple / 64) % 64 + 1,
            math.floor(triple / 64) % 64 + 1) or "="
        parts[#parts + 1] = c ~= nil and BASE64_ALPHABET:sub(
            triple % 64 + 1, triple % 64 + 1) or "="
    end
    return table.concat(parts)
end

local base64_values = {}
for index = 1, #BASE64_ALPHABET do
    base64_values[BASE64_ALPHABET:sub(index, index)] = index - 1
end

local function base64_decode(text)
    if type(text) ~= "string" or #text % 4 ~= 0 then
        return nil
    end
    local parts = {}
    for index = 1, #text, 4 do
        local values = {}
        local padding = 0
        for offset = 0, 3 do
            local character = text:sub(index + offset, index + offset)
            if character == "=" then
                padding = padding + 1
                values[offset + 1] = 0
            elseif padding > 0 or base64_values[character] == nil then
                return nil
            else
                values[offset + 1] = base64_values[character]
            end
        end
        if padding > 2 then
            return nil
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
            a = math.floor(a / 2)
            b = math.floor(b / 2)
            place = place * 2
        end
        parts[index] = string.char(value)
    end
    return table.concat(parts)
end

local function bytes_equal(left, right)
    if #left ~= #right then
        return false
    end
    local difference = 0
    for index = 1, #left do
        local a, b = left:byte(index), right:byte(index)
        local value, place = 0, 1
        for _ = 1, 8 do
            if (a % 2) ~= (b % 2) then
                value = value + place
            end
            a = math.floor(a / 2)
            b = math.floor(b / 2)
            place = place * 2
        end
        difference = difference + value
    end
    return difference == 0
end

local function format_server_error(fields)
    local severity = fields.S or fields.V or "ERROR"
    local code = fields.C
    local message = fields.M or "unknown server error"
    local text = severity .. ": " .. message
    if code then
        text = text .. " (SQLSTATE " .. code .. ")"
    end
    if fields.D then
        text = text .. "; detail: " .. fields.D
    end
    return text
end

local Client = {}
Client.__index = Client

-- Remaining budget for one channel operation: the per-operation timeout
-- capped by the total deadline. Raises when the deadline has passed.
function Client:_operation_timeout_ms()
    local remaining = self._deadline_ms - self._transport.monotonic_ms()
    if remaining <= 0 then
        error("PostgreSQL total timeout exceeded", 0)
    end
    return math.max(1, math.min(self._timeout_ms, math.ceil(remaining)))
end

function Client:_send(bytes)
    local timeout_ms = self:_operation_timeout_ms()
    local ok, failure = pcall(self._channel.send, self._channel, bytes, timeout_ms)
    if not ok then
        if self._transport.monotonic_ms() >= self._deadline_ms then
            error("PostgreSQL total timeout exceeded", 0)
        end
        error("PostgreSQL send failed: " .. tostring(failure), 0)
    end
end

-- Reads exactly count bytes. Returns nil plus an error message on EOF or
-- protocol failure; raises on timeout.
function Client:_read_exact(count)
    local parts = {}
    local received = 0
    while received < count do
        local capacity = math.min(count - received, RECEIVE_CHUNK_BYTES)
        local timeout_ms = self:_operation_timeout_ms()
        local ok, chunk = pcall(
            self._channel.receive, self._channel, capacity, timeout_ms)
        if not ok then
            if self._transport.monotonic_ms() >= self._deadline_ms then
                error("PostgreSQL total timeout exceeded", 0)
            end
            return nil, "PostgreSQL receive failed: " .. tostring(chunk)
        end
        if chunk == nil then
            return nil, "PostgreSQL connection closed by the server"
        end
        if type(chunk) ~= "string" or #chunk == 0 or #chunk > capacity then
            return nil, "PostgreSQL transport returned an invalid chunk"
        end
        parts[#parts + 1] = chunk
        received = received + #chunk
    end
    return table.concat(parts)
end

-- Reads one backend message. Returns the type byte and payload, or nil
-- plus an error message.
function Client:_read_message()
    local header, header_error = self:_read_exact(5)
    if not header then
        return nil, header_error
    end
    local length = unpack_i32(header, 2)
    if length < 4 then
        return nil, "PostgreSQL server sent an invalid message length"
    end
    if length - 4 > Wire.MAX_MESSAGE_BYTES then
        return nil, "PostgreSQL server message exceeds the maximum of "
            .. Wire.MAX_MESSAGE_BYTES .. " bytes"
    end
    if length == 4 then
        return header:sub(1, 1), ""
    end
    local payload, payload_error = self:_read_exact(length - 4)
    if not payload then
        return nil, payload_error
    end
    return header:sub(1, 1), payload
end

local function parse_error_fields(payload)
    local fields = {}
    local offset = 1
    while offset <= #payload do
        local code = payload:sub(offset, offset)
        if code == "\0" then
            break
        end
        local terminator = payload:find("\0", offset + 1, true)
        if not terminator then
            break
        end
        fields[code] = payload:sub(offset + 1, terminator - 1)
        offset = terminator + 1
    end
    return fields
end

local function parse_row_description(payload)
    if #payload < 2 then
        return nil
    end
    local count = unpack_i16(payload, 1)
    local columns = {}
    local offset = 3
    for index = 1, count do
        local terminator = payload:find("\0", offset, true)
        if not terminator or terminator + 18 > #payload + 1 then
            return nil
        end
        columns[index] = payload:sub(offset, terminator - 1)
        offset = terminator + 19
    end
    return columns
end

local function parse_data_row(payload, columns)
    if #payload < 2 then
        return nil
    end
    local count = unpack_i16(payload, 1)
    if count ~= #columns then
        return nil
    end
    local row = {}
    local offset = 3
    for index = 1, count do
        if offset + 3 > #payload then
            return nil
        end
        local length = unpack_i32(payload, offset)
        offset = offset + 4
        if length == 4294967295 then -- -1: SQL NULL, field stays absent
            row[columns[index]] = nil
        else
            if offset + length - 1 > #payload then
                return nil
            end
            row[columns[index]] = payload:sub(offset, offset + length - 1)
            offset = offset + length
        end
    end
    return row
end

local function parse_affected_rows(tag)
    local count = tag:match("^INSERT %d+ (%d+)$")
        or tag:match("^UPDATE (%d+)$")
        or tag:match("^DELETE (%d+)$")
        or tag:match("^SELECT (%d+)$")
        or tag:match("^MERGE (%d+)$")
        or tag:match("^COPY (%d+)$")
        or tag:match("^MOVE (%d+)$")
        or tag:match("^FETCH (%d+)$")
    return count and tonumber(count) or nil
end

local function encode_parameter(value)
    local value_type = type(value)
    if value == nil then
        return nil
    elseif value_type == "string" then
        return value
    elseif value_type == "boolean" then
        return value and "true" or "false"
    elseif value_type == "number" then
        if math.type and math.type(value) == "integer" then
            return string.format("%d", value)
        end
        if value ~= value or value == math.huge or value == -math.huge then
            return nil, "PostgreSQL parameters must be finite numbers"
        end
        if value == math.floor(value) and math.abs(value) < 9007199254740992 then
            return string.format("%.0f", value)
        end
        return string.format("%.17g", value)
    end
    return nil, "unsupported PostgreSQL parameter type: " .. value_type
end

local function frontend_message(type_byte, payload)
    return type_byte .. pack_i32(#payload + 4) .. payload
end

-- Runs one query and drains backend messages until ReadyForQuery, even
-- after a server error, so the connection stays usable. Returns the rows
-- table or nil plus an error message.
function Client:_run_query(send_bytes)
    local ok, send_failure = pcall(self._send, self, send_bytes)
    if not ok then
        self._broken = true
        return nil, tostring(send_failure)
    end

    local last_row_result = nil
    local last_affected_rows = nil
    local columns = nil
    local rows = nil
    local query_error = nil

    while true do
        local read_ok, type_byte, payload = pcall(self._read_message, self)
        if not read_ok then
            self._broken = true
            return nil, tostring(type_byte)
        end
        if type_byte == nil then
            self._broken = true
            return nil, payload
        end

        if type_byte == "Z" then -- ReadyForQuery
            self._transaction_status = payload:sub(1, 1)
            break
        elseif type_byte == "T" then -- RowDescription
            columns = parse_row_description(payload)
            if not columns then
                self._broken = true
                return nil, "PostgreSQL server sent an invalid RowDescription"
            end
            rows = {}
        elseif type_byte == "D" then -- DataRow
            if not columns then
                self._broken = true
                return nil, "PostgreSQL server sent a DataRow without a RowDescription"
            end
            local row = parse_data_row(payload, columns)
            if not row then
                self._broken = true
                return nil, "PostgreSQL server sent an invalid DataRow"
            end
            rows[#rows + 1] = row
        elseif type_byte == "C" then -- CommandComplete
            local tag = payload:match("^[^%z]*") or ""
            local affected = parse_affected_rows(tag)
            if affected ~= nil then
                last_affected_rows = affected
            end
            if rows ~= nil then
                rows.affected_rows = affected
                last_row_result = rows
                rows, columns = nil, nil
            end
        elseif type_byte == "E" then -- ErrorResponse
            if not query_error then
                query_error = format_server_error(parse_error_fields(payload))
            end
            rows, columns = nil, nil
        elseif type_byte == "I" then -- EmptyQueryResponse
            rows, columns = nil, nil
        elseif type_byte == "1" or type_byte == "2" or type_byte == "n"
            or type_byte == "s" or type_byte == "N" or type_byte == "S"
            or type_byte == "A" or type_byte == "v" or type_byte == "t" then
            -- ParseComplete, BindComplete, NoData, PortalSuspended,
            -- NoticeResponse, ParameterStatus, NotificationResponse,
            -- NegotiateProtocolVersion, ParameterDescription: no payload
            -- the caller needs.
        elseif type_byte == "G" or type_byte == "H" or type_byte == "W" then
            if not query_error then
                query_error = "PostgreSQL COPY protocol is not supported"
            end
            self._broken = true
        else
            self._broken = true
            return nil, "PostgreSQL server sent an unexpected message type: "
                .. string.format("%q", type_byte)
        end
    end

    if query_error then
        return nil, query_error
    end
    if last_row_result then
        return last_row_result
    end
    return { affected_rows = last_affected_rows }
end

function Client:query(statement, ...)
    if self._closed or self._broken then
        return nil, "PostgreSQL connection is closed"
    end
    if type(statement) ~= "string" then
        return nil, "PostgreSQL statement must be a string"
    end
    local parameter_count = select("#", ...)
    if parameter_count == 0 then
        return self:_run_query(frontend_message("Q", statement .. "\0"))
    end

    local parameters = { ... }
    local encoded = {}
    for index = 1, parameter_count do
        local value, encode_error = encode_parameter(parameters[index])
        if encode_error then
            return nil, encode_error
        end
        encoded[index] = value
    end

    local bind_parts = { "\0\0", pack_i16(0), pack_i16(parameter_count) }
    for index = 1, parameter_count do
        local value = encoded[index]
        if value == nil then
            bind_parts[#bind_parts + 1] = pack_i32(4294967295)
        else
            bind_parts[#bind_parts + 1] = pack_i32(#value)
            bind_parts[#bind_parts + 1] = value
        end
    end
    bind_parts[#bind_parts + 1] = pack_i16(0)

    local bytes = frontend_message("P", "\0" .. statement .. "\0" .. pack_i16(0))
        .. frontend_message("B", table.concat(bind_parts))
        .. frontend_message("D", "P\0")
        .. frontend_message("E", "\0" .. pack_i32(0))
        .. frontend_message("S", "")
    return self:_run_query(bytes)
end

function Client:close()
    if self._closed then
        return true
    end
    self._closed = true
    if not self._broken then
        -- Terminate is best effort on a normal close; the channel is
        -- closed either way.
        pcall(function()
            local timeout_ms = math.max(1, math.min(
                self._timeout_ms,
                self._deadline_ms - self._transport.monotonic_ms()))
            self._channel:send(frontend_message("X", ""), timeout_ms)
        end)
    end
    local ok, failure = pcall(self._channel.close, self._channel)
    if not ok then
        return nil, tostring(failure)
    end
    return true
end

local function require_password(options, mechanism)
    if options.password == nil then
        return nil, "PostgreSQL server requires " .. mechanism
            .. " authentication but no password is configured"
    end
    return options.password
end

local function refuse_password_without_tls(tls_active, mechanism)
    if tls_active then
        return nil
    end
    return "PostgreSQL server requested " .. mechanism
        .. " authentication without TLS; refusing to send password"
        .. " material over a plaintext connection, set ssl = true"
        .. " or configure SCRAM-SHA-256 or trust authentication"
end

-- Drives the startup phase: optional TLS upgrade, StartupMessage, and
-- authentication until ReadyForQuery. Returns true or nil plus an error.
local function startup(client, options)
    local transport = client._transport
    local channel = client._channel
    local tls_active = false

    if options.ssl then
        local request = pack_i32(8) .. pack_i32(SSL_REQUEST_CODE)
        local ok, failure = pcall(client._send, client, request)
        if not ok then
            return nil, tostring(failure)
        end
        local answer, read_error = client:_read_exact(1)
        if not answer then
            return nil, read_error
        end
        if answer == "N" then
            return nil, "PostgreSQL server does not support TLS but ssl = true"
                .. " requires it"
        elseif answer ~= "S" then
            return nil, "PostgreSQL server sent an invalid SSLRequest response"
        end
        local tls_ok, tls_failure = pcall(function()
            return channel:start_tls(
                options.host,
                options.ssl_verify,
                options.ssl_ca_file,
                client:_operation_timeout_ms())
        end)
        if not tls_ok then
            return nil, "PostgreSQL TLS upgrade failed: " .. tostring(tls_failure)
        end
        tls_active = true
    end

    local startup_payload = pack_i32(PROTOCOL_VERSION)
        .. "user\0" .. options.user .. "\0"
        .. "database\0" .. options.database .. "\0"
        .. "application_name\0" .. options.application_name .. "\0"
        .. "\0"
    local ok, failure = pcall(
        client._send, client, pack_i32(#startup_payload + 4) .. startup_payload)
    if not ok then
        return nil, tostring(failure)
    end

    local scram = nil
    while true do
        local read_ok, type_byte, payload = pcall(client._read_message, client)
        if not read_ok then
            return nil, tostring(type_byte)
        end
        if type_byte == nil then
            return nil, payload
        end

        if type_byte == "Z" then
            client._transaction_status = payload:sub(1, 1)
            return true
        elseif type_byte == "S" or type_byte == "K" or type_byte == "N"
            or type_byte == "v" then
            -- ParameterStatus, BackendKeyData, NoticeResponse,
            -- NegotiateProtocolVersion.
        elseif type_byte == "E" then
            return nil, format_server_error(parse_error_fields(payload))
        elseif type_byte == "R" then
            if #payload < 4 then
                return nil, "PostgreSQL server sent an invalid Authentication message"
            end
            local code = unpack_i32(payload, 1)
            if code == 0 then
                -- AuthenticationOk; ParameterStatus and ReadyForQuery follow.
            elseif code == 3 then
                local refusal = refuse_password_without_tls(
                    tls_active, "cleartext password")
                if refusal then
                    return nil, refusal
                end
                local password, password_error =
                    require_password(options, "cleartext password")
                if not password then
                    return nil, password_error
                end
                local send_ok, send_failure = pcall(
                    client._send, client, frontend_message("p", password .. "\0"))
                if not send_ok then
                    return nil, tostring(send_failure)
                end
            elseif code == 5 then
                local refusal = refuse_password_without_tls(
                    tls_active, "MD5 password")
                if refusal then
                    return nil, refusal
                end
                local password, password_error =
                    require_password(options, "MD5 password")
                if not password then
                    return nil, password_error
                end
                if #payload < 8 then
                    return nil, "PostgreSQL server sent an invalid MD5 salt"
                end
                local salt = payload:sub(5, 8)
                local inner = to_hex(transport.md5(password .. options.user))
                local response = "md5" .. to_hex(transport.md5(inner .. salt))
                local send_ok, send_failure = pcall(
                    client._send, client, frontend_message("p", response .. "\0"))
                if not send_ok then
                    return nil, tostring(send_failure)
                end
            elseif code == 10 then
                local password, password_error =
                    require_password(options, "SASL SCRAM-SHA-256")
                if not password then
                    return nil, password_error
                end
                local mechanisms = {}
                local offset = 5
                while offset <= #payload do
                    local terminator = payload:find("\0", offset, true)
                    if not terminator or terminator == offset then
                        break
                    end
                    mechanisms[#mechanisms + 1] =
                        payload:sub(offset, terminator - 1)
                    offset = terminator + 1
                end
                local offers_plain = false
                local offers_plus = false
                for _, mechanism in ipairs(mechanisms) do
                    if mechanism == "SCRAM-SHA-256" then
                        offers_plain = true
                    elseif mechanism == "SCRAM-SHA-256-PLUS" then
                        offers_plus = true
                    end
                end
                -- Prefer channel binding when TLS is active and the
                -- transport exposes the tls-server-end-point value.
                -- Without it, fall back to plain SCRAM-SHA-256 when the
                -- server offers it; PLUS alone is unusable without TLS.
                local channel_binding = nil
                if tls_active and offers_plus
                    and channel.tls_channel_binding then
                    local binding_ok, binding = pcall(
                        channel.tls_channel_binding, channel)
                    if binding_ok and type(binding) == "string"
                        and #binding > 0 then
                        channel_binding = binding
                    end
                end
                local mechanism = nil
                local gs2_header = "n,,"
                if channel_binding then
                    mechanism = "SCRAM-SHA-256-PLUS"
                    gs2_header = "p=tls-server-end-point,,"
                elseif offers_plain then
                    mechanism = "SCRAM-SHA-256"
                end
                if not mechanism then
                    return nil, "PostgreSQL server does not offer the supported"
                        .. " SASL mechanism SCRAM-SHA-256"
                        .. (offers_plus and not tls_active
                            and " (SCRAM-SHA-256-PLUS requires ssl = true)"
                            or "")
                end
                local client_nonce = base64_encode(transport.random_bytes(18))
                local client_first_bare = "n=,r=" .. client_nonce
                local client_first = gs2_header .. client_first_bare
                scram = {
                    password = password,
                    client_nonce = client_nonce,
                    client_first_bare = client_first_bare,
                    channel_binding_data = gs2_header
                        .. (channel_binding or "")
                }
                local initial = mechanism .. "\0"
                    .. pack_i32(#client_first) .. client_first
                local send_ok, send_failure = pcall(
                    client._send, client, frontend_message("p", initial))
                if not send_ok then
                    return nil, tostring(send_failure)
                end
            elseif code == 11 then
                if not scram then
                    return nil, "PostgreSQL server sent SASLContinue out of sequence"
                end
                local server_first = payload:sub(5)
                local server_nonce = server_first:match("^r=([^,]+)")
                local salt_text = server_first:match(",s=([^,]+)")
                local iterations = tonumber(server_first:match(",i=(%d+)"))
                if not server_nonce or not salt_text or not iterations
                    or server_nonce:sub(1, #scram.client_nonce)
                        ~= scram.client_nonce
                    or iterations < 1 or iterations > MAX_SASL_ITERATIONS then
                    return nil, "PostgreSQL server sent an invalid SCRAM"
                        .. " server-first message"
                end
                local salt = base64_decode(salt_text)
                if not salt or #salt == 0 then
                    return nil, "PostgreSQL server sent an invalid SCRAM salt"
                end
                local salted_password = transport.pbkdf2_sha256(
                    scram.password, salt, iterations, 32)
                local client_final_without_proof = "c="
                    .. base64_encode(scram.channel_binding_data)
                    .. ",r=" .. server_nonce
                local auth_message = scram.client_first_bare .. ","
                    .. server_first .. "," .. client_final_without_proof
                local client_key = transport.hmac_sha256(
                    salted_password, "Client Key")
                local stored_key = transport.sha256(client_key)
                local client_signature = transport.hmac_sha256(
                    stored_key, auth_message)
                local proof = xor_bytes(client_key, client_signature)
                local server_key = transport.hmac_sha256(
                    salted_password, "Server Key")
                scram.expected_server_signature = transport.hmac_sha256(
                    server_key, auth_message)
                scram.password = nil
                local client_final = client_final_without_proof
                    .. ",p=" .. base64_encode(proof)
                local send_ok, send_failure = pcall(
                    client._send, client, frontend_message("p", client_final))
                if not send_ok then
                    return nil, tostring(send_failure)
                end
            elseif code == 12 then
                if not scram or not scram.expected_server_signature then
                    return nil, "PostgreSQL server sent SASLFinal out of sequence"
                end
                local verifier = payload:sub(5):match("^v=([^,]+)")
                local signature = verifier and base64_decode(verifier)
                if not signature
                    or not bytes_equal(signature, scram.expected_server_signature) then
                    return nil, "PostgreSQL SCRAM server signature verification"
                        .. " failed"
                end
                scram = nil
            else
                return nil, "unsupported PostgreSQL authentication method: "
                    .. code
            end
        else
            return nil, "PostgreSQL server sent an unexpected message type"
                .. " during startup: " .. string.format("%q", type_byte)
        end
    end
end

-- Connects and authenticates. transport is the native transport module
-- (or a test double with the same surface); options is the normalized
-- connection options table from common.lua. Returns the client, or nil
-- plus an error message. The channel is always closed on failure.
function Wire.connect(transport, options, timeout_ms, total_timeout_ms, cancel_token)
    local deadline_ms = transport.monotonic_ms() + total_timeout_ms
    local remaining = deadline_ms - transport.monotonic_ms()
    if remaining <= 0 then
        return nil, "PostgreSQL total timeout exceeded"
    end
    local open_ok, channel = pcall(
        transport.open_tcp,
        options.host,
        options.port,
        math.max(1, math.min(timeout_ms, math.ceil(remaining))),
        math.max(1, math.ceil(remaining)),
        cancel_token)
    if not open_ok then
        if transport.monotonic_ms() >= deadline_ms then
            return nil, "PostgreSQL total timeout exceeded"
        end
        return nil, tostring(channel)
    end

    local client = setmetatable({
        _transport = transport,
        _channel = channel,
        _timeout_ms = timeout_ms,
        _deadline_ms = deadline_ms,
        _closed = false,
        _broken = false
    }, Client)

    local started, startup_error = startup(client, options)
    if not started then
        client._broken = true
        pcall(channel.close, channel)
        client._closed = true
        return nil, startup_error
    end
    return client
end

return Wire
