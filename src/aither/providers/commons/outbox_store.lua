local FileSystem = require("aither.fs")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local Cancellation = require("aither.transport.cancellation")
local MetadataFilter = require(
    "aither.providers.commons.metadata_filter")

local OutboxStore = {}

local DEFAULT_MAX_BYTES = 16 * 1024 * 1024
local DEFAULT_RETRY_BASE_DELAY = 1
local DEFAULT_RETRY_MAX_DELAY = 60
local DEFAULT_MAX_BATCH = 16
local MAX_CONFIGURED_DELAY = 31536000

local function validate_options(options)
    if type(options) ~= "table" then
        error("Outbox configuration must be a table", 3)
    end
    if not Validation.is_non_empty_string(options.path) then
        error("Outbox path must be a non-empty file path", 3)
    end
    local max_bytes = options.max_bytes
    if max_bytes == nil then
        max_bytes = DEFAULT_MAX_BYTES
    end
    if not Validation.is_positive_integer(max_bytes) or max_bytes > 1073741824 then
        error("Outbox max_bytes must be a positive integer no greater than 1 GiB", 3)
    end
    local retry_base_delay = options.retry_base_delay
    if retry_base_delay == nil then
        retry_base_delay = DEFAULT_RETRY_BASE_DELAY
    end
    if not Validation.is_positive_integer(retry_base_delay)
        or retry_base_delay > MAX_CONFIGURED_DELAY then
        error("Outbox retry_base_delay must be an integer from 1 second to 1 year", 3)
    end
    local retry_max_delay = options.retry_max_delay
    if retry_max_delay == nil then
        retry_max_delay = DEFAULT_RETRY_MAX_DELAY
    end
    if not Validation.is_positive_integer(retry_max_delay)
        or retry_max_delay < retry_base_delay
        or retry_max_delay > MAX_CONFIGURED_DELAY then
        error("Outbox retry_max_delay must be no less than retry_base_delay and no greater than 1 year", 3)
    end
    local max_batch = options.max_batch
    if max_batch == nil then
        max_batch = DEFAULT_MAX_BATCH
    end
    if not Validation.is_positive_integer(max_batch) or max_batch > 1024 then
        error("Outbox max_batch must be a positive integer no greater than 1024", 3)
    end
    if options.idempotency_namespace ~= nil
        and not Validation.is_non_empty_string(options.idempotency_namespace) then
        error("Outbox idempotency_namespace must be a non-empty string", 3)
    end
    return {
        path = options.path,
        max_bytes = max_bytes,
        retry_base_delay = retry_base_delay,
        retry_max_delay = retry_max_delay,
        max_batch = max_batch,
        idempotency_namespace = options.idempotency_namespace
    }
end

local function valid_message(message, role)
    return type(message) == "table"
        and message.role == role
        and (type(message.content) == "string" or type(message.content) == "table")
end

local function valid_tool_messages(messages)
    if type(messages) ~= "table" then
        return false
    end
    local is_dense = Validation.is_dense_array(messages)
    if not is_dense then
        return false
    end
    for _, message in ipairs(messages) do
        if not valid_message(message, "assistant")
            and not valid_message(message, "tool") then
            return false
        end
    end
    return true
end

local function validate_state(state, kind)
    if type(state) ~= "table"
        or state.version ~= 1
        or state.kind ~= kind
        or not Validation.is_positive_integer(state.next_sequence)
        or state.next_sequence > 9007199254740991
        or not Validation.is_non_empty_string(state.namespace)
        or type(state.operations) ~= "table"
        or not JSON.is_array(state.operations) then
        error("Outbox state has an unsupported or invalid format", 3)
    end

    local previous_sequence = 0
    for index, operation in ipairs(state.operations) do
        if type(operation) ~= "table"
            or not Validation.is_positive_integer(operation.sequence)
            or operation.sequence <= previous_sequence
            or not Validation.is_non_negative_integer(operation.attempts)
            or not Validation.is_finite_number(operation.next_attempt_at)
            or type(operation.action) ~= "string"
            or type(operation.arguments) ~= "table"
            or type(operation.idempotency_key) ~= "string"
            or not Validation.is_non_empty_string(operation.idempotency_key) then
            error("Outbox state contains an invalid operation at index " .. index, 3)
        end
        if operation.last_error ~= nil and type(operation.last_error) ~= "string" then
            error("Outbox state contains an invalid operation error", 3)
        end
        if kind == "session" then
            if operation.action ~= "append_turn"
                and operation.action ~= "clear"
                and operation.action ~= "delete" then
                error("Outbox state contains an unsupported session operation", 3)
            end
            local arguments = operation.arguments
            if not Validation.is_non_empty_string(arguments.session_id)
                or (arguments.options ~= nil and type(arguments.options) ~= "table") then
                error("Outbox state contains invalid session arguments", 3)
            end
            if operation.action == "append_turn"
                and (not valid_message(arguments.user_message, "user")
                    or not valid_message(arguments.assistant_message, "assistant")) then
                error("Outbox state contains invalid session messages", 3)
            end
            if operation.action == "append_turn"
                and arguments.tool_messages ~= nil
                and not valid_tool_messages(arguments.tool_messages) then
                error("Outbox state contains invalid session tool messages", 3)
            end
        else
            if operation.action ~= "upsert" and operation.action ~= "delete"
                and operation.action ~= "delete_matching" then
                error("Outbox state contains an unsupported vector operation", 3)
            end
            local arguments = operation.arguments
            if arguments.options ~= nil and type(arguments.options) ~= "table" then
                error("Outbox state contains invalid vector options", 3)
            end
            if operation.action == "upsert" and type(arguments.entries) ~= "table" then
                error("Outbox state contains invalid vector entries", 3)
            end
            if operation.action == "delete" and type(arguments.document_ids) ~= "table" then
                error("Outbox state contains invalid vector document IDs", 3)
            end
            if operation.action == "delete_matching"
                and (type(arguments.filter) ~= "table"
                    or type(arguments.exclude_ids) ~= "table") then
                error("Outbox state contains invalid delete_matching "
                    .. "arguments", 3)
            end
        end
        previous_sequence = operation.sequence
    end
    if state.next_sequence <= previous_sequence then
        error("Outbox state sequence is not greater than pending operations", 3)
    end
end

local function encode_state(state)
    local ok, encoded = pcall(JSON.encode, state)
    if not ok then
        return nil, tostring(encoded)
    end
    return encoded
end

local function snapshot(value)
    local encoded_ok, encoded = pcall(JSON.encode, value)
    if not encoded_ok then
        return nil, tostring(encoded)
    end
    local decoded_ok, decoded = pcall(JSON.decode, encoded)
    if not decoded_ok then
        return nil, tostring(decoded)
    end
    return decoded
end

local function save_state(path, max_bytes, state)
    local encoded, encode_error = encode_state(state)
    if not encoded then
        return false, "Outbox state could not be encoded: " .. encode_error
    end
    if #encoded > max_bytes then
        return false, "OUTBOX_FULL"
    end
    local saved, save_error = FileSystem.write_atomic(path, encoded)
    if not saved then
        return false, "Outbox state could not be persisted: " .. tostring(save_error)
    end
    return true
end

local function operation_options(operation)
    local options = operation.arguments.options or {}
    local result = {}
    for _, key in ipairs({ "max_turns", "timeout", "total_timeout" }) do
        if options[key] ~= nil then
            result[key] = options[key]
        end
    end
    if operation.action == "append_turn" then
        result.idempotency_key = operation.idempotency_key
    end
    return result
end

local function call_remote(kind, remote, operation, call_options)
    local arguments = operation.arguments
    local options = operation_options(operation)
    if type(call_options) == "table" then
        -- The synchronous first delivery attempt inside enqueue runs
        -- under the caller's cancellation; later retries have no
        -- caller left to cancel them and deliver as queued.
        options = options or {}
        options._aither_cancel_token =
            call_options._aither_cancel_token
        options._aither_is_cancelled =
            call_options._aither_is_cancelled
        options._aither_transport = call_options._aither_transport
    end
    local ok, result, failure = pcall(function()
        if kind == "session" then
            if operation.action == "append_turn" then
                return remote:append_turn(
                    arguments.session_id,
                    arguments.user_message,
                    arguments.assistant_message,
                    options,
                    arguments.tool_messages
                )
            elseif operation.action == "clear" then
                return remote:clear(arguments.session_id, options)
            end
            return remote:delete(arguments.session_id, options)
        end

        if operation.action == "upsert" then
            return remote:upsert(arguments.entries, options)
        end
        if operation.action == "delete_matching" then
            local exclude_ids = {}
            for _, id in ipairs(arguments.exclude_ids) do
                exclude_ids[id] = true
            end
            options.exclude_ids = exclude_ids
            return remote:delete_matching(arguments.filter, options)
        end
        return remote:delete(arguments.document_ids, options)
    end)
    if not ok then
        return false, tostring(result)
    end
    if result == false then
        return false, tostring(failure or "remote provider returned false")
    end
    return true, nil, result
end

local function retry_delay(base_delay, max_delay, attempts)
    local delay = base_delay
    local remaining_doublings = attempts - 1
    while remaining_doublings > 0 and delay < max_delay do
        delay = math.min(max_delay, delay * 2)
        remaining_doublings = remaining_doublings - 1
    end
    return math.min(delay, max_delay)
end

local function normalized_error(message)
    message = tostring(message):sub(1, 1024)
    -- Errors are persisted as JSON, so replace split or invalid UTF-8 bytes.
    local valid, position = utf8.len(message)
    while not valid do
        message = message:sub(1, position - 1) .. "?" .. message:sub(position + 1)
        valid, position = utf8.len(message)
    end
    return message
end

local function new_namespace(kind)
    local temporary_name = os.tmpname()
    os.remove(temporary_name)
    local suffix = temporary_name:gsub("[^%w%-]", "")
    if suffix == "" then
        error("Unable to generate an Outbox idempotency namespace", 3)
    end
    return kind .. "-" .. suffix
end

local function copy_state(state)
    local copy = {
        version = state.version,
        kind = state.kind,
        next_sequence = state.next_sequence,
        namespace = state.namespace,
        operations = JSON.array()
    }
    for index, operation in ipairs(state.operations) do
        local operation_copy = {}
        for key, value in pairs(operation) do
            operation_copy[key] = value
        end
        copy.operations[index] = operation_copy
    end
    return copy
end

local function make_status(state, last_error, max_bytes)
    local failed = 0
    local oldest_pending_at
    for _, operation in ipairs(state.operations) do
        if operation.last_error then
            failed = failed + 1
        end
        if not oldest_pending_at or operation.sequence < oldest_pending_at then
            oldest_pending_at = operation.sequence
        end
    end
    return {
        pending = #state.operations,
        failed = failed,
        oldest_pending_sequence = oldest_pending_at,
        last_error = last_error
            or (state.operations[1] and state.operations[1].last_error),
        bytes = #assert(encode_state(state)),
        max_bytes = max_bytes
    }
end

function OutboxStore.new(kind, remote, options)
    if kind ~= "session" and kind ~= "vector" then
        error("Outbox store kind must be 'session' or 'vector'", 2)
    end
    local validated = validate_options(options)
    if type(remote) ~= "table" then
        error("Outbox requires a remote store", 2)
    end
    local required_methods = kind == "session"
        and { "load", "append_turn", "clear", "delete" }
        or { "upsert", "search" }
    for _, method in ipairs(required_methods) do
        if type(remote[method]) ~= "function" then
            error("Outbox remote store must expose " .. method, 2)
        end
    end

    local lock, lock_error = FileSystem.acquire_lock(validated.path .. ".lock")
    if not lock then
        error("Unable to acquire Outbox lock: " .. tostring(lock_error), 2)
    end

    local function fail_initialization(message)
        lock:close()
        error(message, 2)
    end

    local raw_state, read_error = FileSystem.read_file(validated.path, validated.max_bytes)
    local state
    if raw_state == nil and read_error == "not_found" then
        state = {
            version = 1,
            kind = kind,
            next_sequence = 1,
            namespace = validated.idempotency_namespace
                or new_namespace(kind),
            operations = JSON.array()
        }
        local saved, save_error = save_state(validated.path, validated.max_bytes, state)
        if not saved then
            fail_initialization(save_error)
        end
    elseif raw_state == nil then
        fail_initialization("Unable to read Outbox state: " .. tostring(read_error))
    else
        local decoded_ok, decoded = pcall(JSON.decode, raw_state)
        if not decoded_ok then
            fail_initialization("Outbox state contains invalid JSON: " .. tostring(decoded))
        end
        state = decoded
        local valid, state_error = pcall(validate_state, state, kind)
        if not valid then
            fail_initialization(tostring(state_error))
        end
        if kind == "vector" then
            for _, operation in ipairs(state.operations) do
                if operation.action == "delete"
                    and type(remote.delete) ~= "function" then
                    fail_initialization("Outbox state has pending deletes but remote VectorStore does not support delete")
                end
                if operation.action == "delete_matching"
                    and type(remote.delete_matching) ~= "function" then
                    fail_initialization("Outbox state has pending "
                        .. "delete_matching operations but remote "
                        .. "VectorStore does not support delete_matching")
                end
            end
        end
    end

    local last_error
    local closed = false
    local store = {}

    local function persist(next_state)
        local saved, save_error = save_state(
            validated.path,
            validated.max_bytes,
            next_state
        )
        if saved then
            state = next_state
            last_error = nil
            return true
        end
        last_error = save_error
        return false, save_error
    end

    local function flush(force, call_options)
        if closed then
            error("Outbox store is closed", 3)
        end
        local attempted = 0
        local delivered = 0
        local last_delivered_sequence
        local last_delivered_result
        while attempted < validated.max_batch and #state.operations > 0 do
            local operation = state.operations[1]
            if not force and operation.next_attempt_at > os.time() then
                break
            end
            attempted = attempted + 1
            local succeeded, remote_error, remote_result =
                call_remote(kind, remote, operation, call_options)
            local next_state = copy_state(state)
            if succeeded then
                last_delivered_sequence = operation.sequence
                last_delivered_result = remote_result
                table.remove(next_state.operations, 1)
                local saved, save_error = persist(next_state)
                if not saved then
                    last_error = save_error
                    break
                end
                delivered = delivered + 1
            else
                operation = next_state.operations[1]
                operation.attempts = operation.attempts + 1
                operation.last_error = normalized_error(remote_error)
                operation.next_attempt_at = os.time() + retry_delay(
                    validated.retry_base_delay,
                    validated.retry_max_delay,
                    operation.attempts
                )
                local saved, save_error = persist(next_state)
                if not saved then
                    last_error = normalized_error(
                        save_error .. "; remote write failed: " .. remote_error
                    )
                    break
                end
                last_error = normalized_error(remote_error)
                break
            end
        end
        return {
            attempted = attempted,
            delivered = delivered,
            remaining = #state.operations,
            last_error = last_error,
            last_delivered_sequence = last_delivered_sequence,
            last_delivered_result = last_delivered_result
        }
    end

    local function pending_session(session_id)
        for _, operation in ipairs(state.operations) do
            if operation.arguments.session_id == session_id then
                return operation
            end
        end
    end

    local function enqueue(action, arguments)
        if closed then
            error("Outbox store is closed", 3)
        end
        -- A call cancelled before enqueue queues nothing. Once queued,
        -- the write is durable and a later cancel does not retract it;
        -- only the synchronous first delivery attempt below still runs
        -- under the caller's cancellation.
        Cancellation.check(arguments.options, "Outbox store")
        local call_options = arguments.options
        arguments.options = Cancellation.strip(arguments.options)
        local stable_arguments, snapshot_error = snapshot(arguments)
        if not stable_arguments then
            return false, "Outbox operation is not JSON-serializable: " .. snapshot_error
        end
        local next_state = copy_state(state)
        local sequence = next_state.next_sequence
        if sequence >= 9007199254740991 then
            return false, "OUTBOX_SEQUENCE_EXHAUSTED"
        end
        next_state.next_sequence = sequence + 1
        local operation = {
            sequence = sequence,
            idempotency_key = next_state.namespace .. ":" .. tostring(sequence),
            action = action,
            arguments = stable_arguments,
            attempts = 0,
            next_attempt_at = os.time()
        }
        next_state.operations[#next_state.operations + 1] = operation
        local saved, save_error = persist(next_state)
        if not saved then
            return false, save_error
        end
        local flush_result = flush(false, call_options)
        if kind == "vector"
            and (action == "delete" or action == "delete_matching") then
            if flush_result.last_delivered_sequence == sequence
                and type(flush_result.last_delivered_result) == "number" then
                return flush_result.last_delivered_result
            end
            return 0, "queued in local outbox"
        end
        return true
    end

    if kind == "session" then
        store.load = function(_, session_id, options)
            flush(false)
            local pending = pending_session(session_id)
            if pending then
                error(
                    "SessionStore session has pending local outbox writes: "
                        .. tostring(pending.last_error or last_error or "retry is scheduled"),
                    2
                )
            end
            return remote:load(session_id, options)
        end
        store.append_turn = function(
            _,
            session_id,
            user_message,
            assistant_message,
            options,
            tool_messages
        )
            if tool_messages ~= nil and not valid_tool_messages(tool_messages) then
                error("SessionStore tool messages must be a dense message array", 2)
            end
            return enqueue("append_turn", {
                session_id = session_id,
                user_message = user_message,
                assistant_message = assistant_message,
                options = options,
                tool_messages = tool_messages
            })
        end
        store.clear = function(_, session_id, options)
            return enqueue("clear", {
                session_id = session_id,
                options = options
            })
        end
        store.delete = function(_, session_id, options)
            return enqueue("delete", {
                session_id = session_id,
                options = options
            })
        end
    else
        store.upsert = function(_, entries, options)
            return enqueue("upsert", {
                entries = entries,
                options = options
            })
        end
        store.search = function(_, vector, options)
            Cancellation.check(options, "Outbox store")
            flush(false)
            return remote:search(vector, options)
        end
        store.dimensions = remote.dimensions
        store.supports_metadata_filter = remote.supports_metadata_filter
        store.supports_worker_transport =
            remote.supports_worker_transport
        store.supports_min_score = remote.supports_min_score
        store.tombstone_retention_seconds =
            remote.tombstone_retention_seconds
        if type(remote.prune_tombstones) == "function" then
            store.prune_tombstones = function(_, options)
                Cancellation.check(options, "Outbox store")
                flush(false)
                if #state.operations > 0 then
                    error("VectorStore outbox has " .. #state.operations
                        .. " pending writes; retry_persistence must drain "
                        .. "the queue before prune_tombstones can see "
                        .. "every accepted delete", 2)
                end
                return remote:prune_tombstones(options)
            end
        end
        if type(remote.scan_entries) == "function" then
            store.scan_entries = function(_, options)
                Cancellation.check(options, "Outbox store")
                flush(false)
                if #state.operations > 0 then
                    error("VectorStore outbox has " .. #state.operations
                        .. " pending writes; retry_persistence must drain "
                        .. "the queue before scan_entries can see every "
                        .. "accepted document", 2)
                end
                return remote:scan_entries(options)
            end
        end
        if type(remote.delete) == "function" then
            store.delete = function(_, document_ids, options)
                return enqueue("delete", {
                    document_ids = document_ids,
                    options = options
                })
            end
        end
        -- delete_matching queues like delete, so chunked indexing
        -- stale-chunk cleanup and chunk deletion on delete_documents
        -- keep their ordering behind queued upserts instead of the
        -- wrapper hiding the capability. The exclude_ids set is
        -- stored as a sorted array, the JSON form of the set.
        if type(remote.delete_matching) == "function" then
            store.delete_matching = function(_, filter, options)
                local normalized = MetadataFilter.validate(
                    filter, "Outbox VectorStore")
                if normalized == nil then
                    error("Outbox VectorStore delete_matching requires "
                        .. "a filter", 2)
                end
                local exclude_ids = {}
                local exclude_set = options and options.exclude_ids
                if exclude_set ~= nil then
                    if type(exclude_set) ~= "table" then
                        error("Outbox VectorStore delete_matching "
                            .. "exclude_ids must be a set of document "
                            .. "IDs", 2)
                    end
                    for id in pairs(exclude_set) do
                        if not Validation.is_non_empty_string(id) then
                            error("Outbox VectorStore delete_matching "
                                .. "exclude_ids must be a set of "
                                .. "document IDs", 2)
                        end
                        exclude_ids[#exclude_ids + 1] = id
                    end
                    table.sort(exclude_ids)
                end
                local call_options = {}
                for key, value in pairs(options or {}) do
                    if key ~= "exclude_ids" then
                        call_options[key] = value
                    end
                end
                return enqueue("delete_matching", {
                    filter = normalized,
                    exclude_ids = JSON.array(exclude_ids),
                    options = call_options
                })
            end
        end
    end

    store.retry_pending = function(_, retry_options)
        if closed then
            error("Outbox store is closed", 2)
        end
        if retry_options ~= nil and type(retry_options) ~= "table" then
            error("Outbox retry options must be a table", 2)
        end
        if retry_options and retry_options.force ~= nil
            and type(retry_options.force) ~= "boolean" then
            error("Outbox retry force must be a boolean", 2)
        end
        local result = flush(retry_options and retry_options.force == true)
        -- last_delivered_* is internal flush plumbing for enqueue callers;
        -- the public retry contract is AitherPersistenceRetryResult.
        return {
            attempted = result.attempted,
            delivered = result.delivered,
            remaining = result.remaining,
            last_error = result.last_error
        }
    end

    store.status = function()
        if closed then
            error("Outbox store is closed", 2)
        end
        return make_status(state, last_error, validated.max_bytes)
    end

    store.close = function()
        if closed then
            return true
        end
        closed = true
        local close_ok, close_error = true, nil
        if type(remote.close) == "function" then
            local close_result
            close_ok, close_result, close_error = pcall(remote.close, remote)
            if close_ok and close_result == false then
                close_ok = false
                close_error = close_error or "remote provider close returned false"
            elseif not close_ok then
                close_error = close_result
            end
        end
        lock:close()
        if not close_ok then
            return false, tostring(close_error)
        end
        return true
    end

    return store
end

return OutboxStore
