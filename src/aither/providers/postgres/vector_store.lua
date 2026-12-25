local JSON = require("aither.codecs.json")
local Common = require("aither.providers.postgres.common")
local Validation = require("aither.utils.validation")
local MetadataFilter = require("aither.providers.commons.metadata_filter")
local TombstoneRetention = require(
    "aither.providers.commons.tombstone_retention")

local PostgresVectorStore = {}
local unpack_values = table.unpack or unpack

local DELETE_BATCH_SIZE = 1000
local MAX_INDEXED_DIMENSIONS = 2000

local function validate_vector(vector, expected_dimensions)
    if type(vector) ~= "table" then
        error("PostgreSQL VectorStore vector has an invalid dimension", 3)
    end
    local is_dense, dimensions = Validation.is_dense_array(vector)
    if not is_dense or dimensions ~= expected_dimensions then
        error("PostgreSQL VectorStore vector has an invalid dimension", 3)
    end
    for index = 1, expected_dimensions do
        if not Validation.is_finite_number(vector[index]) then
            error("PostgreSQL VectorStore vector must be a dense finite numeric array", 3)
        end
    end

    local values = {}
    local magnitude_squared = 0
    for index = 1, expected_dimensions do
        values[index] = string.format("%.17g", vector[index])
        magnitude_squared = magnitude_squared + vector[index] * vector[index]
    end
    if not Validation.is_finite_number(magnitude_squared) then
        error("PostgreSQL VectorStore vector magnitude must be finite", 3)
    end
    if magnitude_squared == 0 then
        error("PostgreSQL VectorStore cosine vectors cannot be zero vectors", 3)
    end
    return "[" .. table.concat(values, ",") .. "]"
end

local function validate_model(model)
    if not Validation.is_non_empty_string(model) then
        error("PostgreSQL VectorStore model must be a non-empty string", 3)
    end
end

local function normalize_document(document)
    if type(document) ~= "table"
        or not Validation.is_non_empty_string(document.id)
        or not Validation.is_non_empty_string(document.text) then
        error("PostgreSQL VectorStore requires a document with non-empty id and text", 3)
    end
    if document.metadata ~= nil and type(document.metadata) ~= "table" then
        error("PostgreSQL VectorStore document metadata must be a table", 3)
    end
    return document.metadata or {}
end

local function options_for_store(options)
    if type(options) ~= "table" then
        error("PostgreSQL VectorStore options must be a table", 2)
    end
    Common.validate_connection_options(options)
    local dimensions = Common.normalize_positive_integer(
        options.dimensions, "PostgreSQL VectorStore dimensions")
    if dimensions > MAX_INDEXED_DIMENSIONS then
        error(
            "PostgreSQL VectorStore dimensions must not exceed "
                .. MAX_INDEXED_DIMENSIONS,
            2
        )
    end

    if options.clock ~= nil and type(options.clock) ~= "function" then
        error("PostgreSQL VectorStore clock must be a function", 2)
    end
    local schema = options.schema or "aither"
    local table_name = options.table_name or "vector_documents"
    -- Tombstones live in a sibling table so a scan can page entries
    -- and deleted IDs in one ID order.
    local tombstone_table_name = table_name .. "_tombstones"
    return {
        raw_options = options,
        schema = schema,
        table_name = table_name,
        table = Common.qualified_table(schema, table_name),
        tombstone_table = Common.qualified_table(
            schema, tombstone_table_name),
        tombstone_table_name = tombstone_table_name,
        index = Common.quote_identifier(
            table_name .. "_embedding_hnsw_idx",
            "PostgreSQL index name"
        ),
        model_index = Common.quote_identifier(
            table_name:sub(1, 52) .. "_model_idx",
            "PostgreSQL model index name"
        ),
        tombstone_index = Common.quote_identifier(
            table_name:sub(1, 44) .. "_tombstones_deleted_idx",
            "PostgreSQL tombstone index name"
        ),
        dimensions = dimensions,
        tombstone_retention_seconds =
            TombstoneRetention.validate_retention(
                options.tombstone_retention_seconds,
                "PostgreSQL VectorStore"),
        clock = options.clock,
        component = "vectors:" .. table_name .. ":" .. dimensions
    }
end

local check_table_dimensions

local function ensure_schema(client, store)
    Common.query(client, "CREATE EXTENSION IF NOT EXISTS vector")
    Common.ensure_migration_table(client, store.schema)
    Common.apply_migration(
        client,
        store.schema,
        store.component,
        1,
        {
            "CREATE TABLE IF NOT EXISTS " .. store.table .. [[ (
                document_id text PRIMARY KEY,
                document_text text NOT NULL,
                metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
                embedding_model text NOT NULL
                    CHECK (btrim(embedding_model) <> ''),
                dimensions integer NOT NULL CHECK (dimensions = ]]
                .. store.dimensions .. [[),
                embedding vector(]] .. store.dimensions .. [[) NOT NULL,
                CHECK (dimensions = vector_dims(embedding))
            )]],
            "CREATE INDEX IF NOT EXISTS " .. store.index
                .. " ON " .. store.table
                .. " USING hnsw (embedding vector_cosine_ops)"
        }
    )
    Common.apply_migration(
        client,
        store.schema,
        store.component .. ":model-index",
        1,
        {
            "CREATE INDEX IF NOT EXISTS " .. store.model_index
                .. " ON " .. store.table .. " (embedding_model, dimensions)"
        }
    )
    Common.apply_migration(
        client,
        store.schema,
        store.component .. ":tombstones",
        2,
        {
            "CREATE TABLE IF NOT EXISTS " .. store.tombstone_table .. [[ (
                document_id text PRIMARY KEY,
                deleted_at timestamptz NOT NULL
                    DEFAULT transaction_timestamp()
            )]],
            -- Pruning deletes by deleted_at; without this index it
            -- scans the whole tombstone table on every write batch.
            "CREATE INDEX IF NOT EXISTS " .. store.tombstone_index
                .. " ON " .. store.tombstone_table .. " (deleted_at)"
        }
    )

    check_table_dimensions(client, store)
end

-- Read-only counterpart of ensure_schema for scan_entries: verify the
-- table exists at the configured dimensions without creating the
-- extension, schema, table, or indexes as a side effect of a read.
check_table_dimensions = function(client, store, read_only,
    allow_missing)
    local relation = '"' .. store.schema .. '"."' .. store.table_name .. '"'
    local tombstone_relation = '"' .. store.schema .. '"."'
        .. store.tombstone_table_name .. '"'
    local columns = Common.query(
        client,
        [[
            SELECT format_type(attribute.atttypid, attribute.atttypmod) AS vector_type,
                   (to_regclass($2) IS NOT NULL)::text AS tombstone_exists
            FROM pg_attribute AS attribute
            WHERE attribute.attrelid = to_regclass($1)
              AND attribute.attname = 'embedding'
              AND NOT attribute.attisdropped
        ]],
        relation,
        tombstone_relation
    )
    if not columns[1] then
        if read_only and allow_missing then
            -- The document table may be gone (or never created) while
            -- tombstones remain; the scan still has to see them, or a
            -- migration would re-add the deleted IDs and the upsert
            -- would clear their tombstones.
            local tombstone = Common.query(
                client,
                "SELECT (to_regclass($1) IS NOT NULL)::text"
                    .. " AS tombstone_exists",
                tombstone_relation
            )
            return false,
                tombstone[1] and tombstone[1].tombstone_exists == "true"
        end
        if read_only then
            error(
                "PostgreSQL VectorStore table " .. store.table
                    .. " does not exist; scan_entries does not create "
                    .. "schema, so index documents first or check the "
                    .. "configured schema and table_name",
                2
            )
        end
        error(
            "PostgreSQL VectorStore table has a different embedding dimension; "
                .. "use a distinct table_name for each dimension",
            2
        )
    end
    if columns[1].vector_type ~= "vector(" .. store.dimensions .. ")" then
        error(
            "PostgreSQL VectorStore table has a different embedding dimension; "
                .. "use a distinct table_name for each dimension",
            2
        )
    end
    return true, columns[1].tombstone_exists == "true"
end

-- Record or clear tombstones for a batch of IDs inside the caller's
-- transaction, so a delete and its tombstone, or an upsert and the
-- tombstone it clears, land together or not at all.
local function record_tombstones(client, store, document_ids)
    for first = 1, #document_ids, DELETE_BATCH_SIZE do
        local last = math.min(
            first + DELETE_BATCH_SIZE - 1, #document_ids)
        local values = {}
        for index = first, last do
            values[#values + 1] = "($" .. (index - first + 1) .. ")"
        end
        Common.query(
            client,
            "INSERT INTO " .. store.tombstone_table
                .. " (document_id) VALUES "
                .. table.concat(values, ", ")
                .. " ON CONFLICT (document_id) DO UPDATE SET"
                .. " deleted_at = transaction_timestamp()",
            unpack_values(document_ids, first, last)
        )
    end
end

local function clear_tombstones(client, store, document_ids)
    for first = 1, #document_ids, DELETE_BATCH_SIZE do
        local last = math.min(
            first + DELETE_BATCH_SIZE - 1, #document_ids)
        local placeholders = {}
        for index = first, last do
            placeholders[#placeholders + 1] = "$" .. (index - first + 1)
        end
        Common.query(
            client,
            "DELETE FROM " .. store.tombstone_table
                .. " WHERE document_id IN ("
                .. table.concat(placeholders, ", ") .. ")",
            unpack_values(document_ids, first, last)
        )
    end
end

-- Prune tombstones older than the retention window. deleted_at is
-- always recorded, so nothing needs backfilling here. Returns the
-- number pruned; the caller decides the transaction boundary.
local function prune_tombstones(client, store, retention, now, now_pinned)
    -- Without a pinned clock, compare against the database clock:
    -- deleted_at carries sub-second precision while os.time() floors
    -- to whole seconds, so a client-side cutoff would keep a
    -- tombstone deleted in the current second even at zero
    -- retention, and client/server clock skew would shift the window.
    local result
    if now_pinned or store.clock then
        result = Common.query(
            client,
            "DELETE FROM " .. store.tombstone_table
                .. " WHERE deleted_at <= to_timestamp($1::double precision)",
            string.format("%.17g", now - retention)
        )
    else
        result = Common.query(
            client,
            "DELETE FROM " .. store.tombstone_table
                .. " WHERE deleted_at <= transaction_timestamp()"
                .. " - ($1::double precision * interval '1 second')",
            string.format("%.17g", retention)
        )
    end
    store.last_tombstone_prune_at = now
    return tonumber(result.affected_rows or 0)
end

-- Opportunistic pruning on writes, throttled per store instance so a
-- hot write path does not pay a delete scan every call.
local function prune_expired_tombstones(client, store)
    local now = store.clock and store.clock() or os.time()
    if store.last_tombstone_prune_at ~= nil
        and now - store.last_tombstone_prune_at
            < TombstoneRetention.PRUNE_INTERVAL_SECONDS then
        return
    end
    prune_tombstones(
        client, store, store.tombstone_retention_seconds, now)
end

local function with_store_connection(store, call_options, callback)
    return Common.with_connection(store.raw_options, call_options, function(client)
        ensure_schema(client, store)
        return callback(client)
    end)
end

function PostgresVectorStore.new(options)
    local store = options_for_store(options)
    local provider = {
        supports_metadata_filter = true,
        supports_min_score = true,
        dimensions = store.dimensions,
        tombstone_retention_seconds = store.tombstone_retention_seconds
    }

    function provider:upsert(entries, call_options)
        local count = Common.validate_dense_array(
            entries,
            "PostgreSQL VectorStore entries"
        )
        if count == 0 then
            return true
        end

        local normalized = {}
        local seen_ids = {}
        for index = 1, count do
            local entry = entries[index]
            if type(entry) ~= "table"
                or type(entry.dimensions) ~= "number"
                or entry.dimensions ~= store.dimensions then
                error(
                    "PostgreSQL VectorStore entry dimension does not match the configured collection",
                    2
                )
            end
            validate_model(entry.model)
            local metadata = normalize_document(entry.document)
            local vector = validate_vector(entry.vector, store.dimensions)
            if seen_ids[entry.document.id] then
                error(
                    "PostgreSQL VectorStore entries contain duplicate document id '"
                        .. entry.document.id .. "'",
                    2
                )
            end
            seen_ids[entry.document.id] = true
            normalized[index] = {
                document = entry.document,
                metadata = JSON.encode(metadata),
                vector = vector,
                model = entry.model
            }
        end

        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                prune_expired_tombstones(client, store)
                local upserted_ids = {}
                for index, entry in ipairs(normalized) do
                    upserted_ids[index] = entry.document.id
                end
                -- An explicit upsert is the intent to bring an ID
                -- back, so it clears any tombstone for it.
                clear_tombstones(client, store, upserted_ids)
                for _, entry in ipairs(normalized) do
                    Common.query(
                        client,
                        [[
                            INSERT INTO ]] .. store.table .. [[ (
                                document_id,
                                document_text,
                                metadata,
                                embedding_model,
                                dimensions,
                                embedding
                            )
                            VALUES ($1, $2, $3::jsonb, $4, $5::integer, $6::vector)
                            ON CONFLICT (document_id) DO UPDATE SET
                                document_text = EXCLUDED.document_text,
                                metadata = EXCLUDED.metadata,
                                embedding_model = EXCLUDED.embedding_model,
                                dimensions = EXCLUDED.dimensions,
                                embedding = EXCLUDED.embedding
                        ]],
                        entry.document.id,
                        entry.document.text,
                        entry.metadata,
                        entry.model,
                        store.dimensions,
                        entry.vector
                    )
                end
                return true
            end)
        end)
    end

    function provider:search(vector, call_options)
        if type(call_options) ~= "table" then
            error("PostgreSQL VectorStore search limit must be a positive integer", 2)
        end
        local limit = Common.normalize_positive_integer(
            call_options.limit, "PostgreSQL VectorStore search limit")
        if call_options.dimensions ~= store.dimensions then
            error("PostgreSQL VectorStore query dimension does not match the collection", 2)
        end
        validate_model(call_options.model)
        local query_vector = validate_vector(vector, store.dimensions)
        local filter = MetadataFilter.validate(
            call_options.filter, "PostgreSQL VectorStore")
        if call_options.min_score ~= nil
            and not Validation.is_finite_number(call_options.min_score) then
            error("PostgreSQL VectorStore min_score must be a "
                .. "finite number", 2)
        end

        -- Optional conditions append bind parameters after the fixed
        -- $1..$4 prefix, so filter and min_score compose in any
        -- combination. The min_score condition is inclusive and runs
        -- inside the filtered CTE, before ORDER BY and LIMIT, so
        -- below-threshold rows never consume a result slot.
        local conditions = ""
        local parameters = {
            query_vector,
            call_options.model,
            store.dimensions,
            limit
        }
        if filter then
            parameters[#parameters + 1] = JSON.encode(filter)
            conditions = conditions
                .. "\n                              AND metadata @> $"
                .. #parameters .. "::jsonb"
        end
        if call_options.min_score ~= nil then
            parameters[#parameters + 1] = string.format(
                "%.17g", call_options.min_score)
            conditions = conditions
                .. "\n                              AND 1 - (embedding <=> $1::vector)"
                .. " >= $" .. #parameters .. "::double precision"
        end

        return with_store_connection(store, call_options, function(client)
            local rows = Common.query(
                client,
                [[
                        WITH filtered_documents AS MATERIALIZED (
                            SELECT document_id, document_text, metadata, embedding
                            FROM ]] .. store.table .. [[
                            WHERE embedding_model = $2
                              AND dimensions = $3::integer]] .. conditions .. [[
                        )
                        SELECT document_id, document_text,
                               metadata::text AS metadata_json,
                               1 - (embedding <=> $1::vector) AS score
                        FROM filtered_documents
                        ORDER BY embedding <=> $1::vector ASC, document_id ASC
                        LIMIT $4::integer
                    ]],
                unpack_values(parameters)
            )
            local results = {}
            for index, row in ipairs(rows) do
                local score = tonumber(row.score)
                if not Validation.is_finite_number(score) then
                    error("PostgreSQL VectorStore returned an invalid score", 2)
                end
                local metadata = JSON.decode(row.metadata_json)
                if type(metadata) ~= "table" then
                    error("PostgreSQL VectorStore returned invalid document metadata", 2)
                end
                results[index] = {
                    document = {
                        id = row.document_id,
                        text = row.document_text,
                        metadata = metadata
                    },
                    score = score
                }
            end
            return results
        end)
    end

    function provider:delete_matching(filter, call_options)
        local normalized = MetadataFilter.validate(
            filter, "PostgreSQL VectorStore")
        if normalized == nil then
            error("PostgreSQL VectorStore delete_matching requires a filter", 2)
        end
        local exclude_ids = {}
        if call_options and type(call_options.exclude_ids) == "table" then
            for id in pairs(call_options.exclude_ids) do
                if Validation.is_non_empty_string(id) then
                    exclude_ids[#exclude_ids + 1] = id
                end
            end
        end
        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                prune_expired_tombstones(client, store)
                local result
                if #exclude_ids > 0 then
                    local placeholders = {}
                    for index = 1, #exclude_ids do
                        placeholders[index] = "$" .. (index + 1)
                    end
                    result = Common.query(
                        client,
                        "DELETE FROM " .. store.table
                            .. " WHERE metadata @> $1::jsonb"
                            .. " AND document_id NOT IN ("
                            .. table.concat(placeholders, ", ") .. ")"
                            .. " RETURNING document_id",
                        JSON.encode(normalized),
                        unpack_values(exclude_ids)
                    )
                else
                    result = Common.query(
                        client,
                        "DELETE FROM " .. store.table
                            .. " WHERE metadata @> $1::jsonb"
                            .. " RETURNING document_id",
                        JSON.encode(normalized)
                    )
                end
                local deleted_ids = {}
                for index, row in ipairs(result) do
                    deleted_ids[index] = row.document_id
                end
                record_tombstones(client, store, deleted_ids)
                return #deleted_ids
            end)
        end)
    end

    function provider:delete(document_ids, call_options)
        local count = Common.validate_dense_array(
            document_ids,
            "PostgreSQL VectorStore document IDs"
        )
        local seen_ids = {}
        for index = 1, count do
            local id = document_ids[index]
            if not Validation.is_non_empty_string(id) then
                error("PostgreSQL VectorStore document ID must be a non-empty string", 2)
            end
            if seen_ids[id] then
                error("PostgreSQL VectorStore document IDs contain a duplicate id", 2)
            end
            seen_ids[id] = true
        end
        if count == 0 then
            return 0
        end

        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                prune_expired_tombstones(client, store)
                -- Tombstone every requested ID, present or not: the
                -- delete is the intent, and a later source migration
                -- must not re-add it. The return value still counts
                -- only documents actually removed.
                record_tombstones(client, store, document_ids)
                local deleted = 0
                for first = 1, count, DELETE_BATCH_SIZE do
                    local last = math.min(first + DELETE_BATCH_SIZE - 1, count)
                    local placeholders = {}
                    for index = first, last do
                        placeholders[#placeholders + 1] = "$" .. (#placeholders + 1)
                    end
                    local result = Common.query(
                        client,
                        "DELETE FROM " .. store.table
                            .. " WHERE document_id IN ("
                            .. table.concat(placeholders, ", ") .. ")",
                        unpack_values(document_ids, first, last)
                    )
                    deleted = deleted + tonumber(result.affected_rows or 0)
                end
                return deleted
            end)
        end)
    end

    function provider:scan_entries(call_options)
        if type(call_options) ~= "table" then
            error("PostgreSQL VectorStore scan_entries limit must be a positive integer", 2)
        end
        local limit = Common.normalize_positive_integer(
            call_options.limit, "PostgreSQL VectorStore scan_entries limit")
        if call_options.cursor ~= nil
            and not Validation.is_non_empty_string(call_options.cursor) then
            error("PostgreSQL VectorStore scan_entries cursor must be a non-empty string", 2)
        end
        return Common.with_connection(
            store.raw_options, call_options, function(client)
            local table_exists, tombstone_exists = check_table_dimensions(
                client, store, true,
                call_options.allow_missing == true)
            if not table_exists and not tombstone_exists then
                return { entries = {}, tombstoned_ids = {} }
            end
            -- Entries and tombstones share one ID order, one page
            -- limit, and one cursor. A store created before
            -- tombstones has no tombstone table until the next write
            -- runs ensure_schema; nothing was recorded yet, so the
            -- scan reads entries only. The same holds in reverse for
            -- a dropped document table with tombstones left behind.
            local scanned
            if table_exists and tombstone_exists then
                scanned = [[
                    SELECT document_id, document_text,
                           metadata::text AS metadata_json,
                           embedding_model, dimensions,
                           false AS tombstone
                    FROM ]] .. store.table .. [[
                    UNION ALL
                    SELECT tombstone.document_id, NULL, NULL, NULL, NULL,
                           true
                    FROM ]] .. store.tombstone_table .. [[ AS tombstone
                    WHERE NOT EXISTS (
                        SELECT 1 FROM ]] .. store.table .. [[ AS document
                        WHERE document.document_id
                            = tombstone.document_id
                    )]]
            elseif table_exists then
                scanned = [[
                    SELECT document_id, document_text,
                           metadata::text AS metadata_json,
                           embedding_model, dimensions,
                           false AS tombstone
                    FROM ]] .. store.table
            else
                scanned = [[
                    SELECT document_id, NULL AS document_text,
                           NULL AS metadata_json,
                           NULL AS embedding_model,
                           NULL AS dimensions,
                           true AS tombstone
                    FROM ]] .. store.tombstone_table
            end
            -- Fetch one extra row to know whether another page exists
            -- without a second count query.
            local rows
            if call_options.cursor then
                rows = Common.query(
                    client,
                    "SELECT document_id, document_text, metadata_json,"
                        .. " embedding_model, dimensions, tombstone"
                        .. " FROM (" .. scanned .. ") AS scanned"
                        .. " WHERE document_id > $1"
                        .. " ORDER BY document_id ASC"
                        .. " LIMIT $2::integer",
                    call_options.cursor,
                    limit + 1
                )
            else
                rows = Common.query(
                    client,
                    "SELECT document_id, document_text, metadata_json,"
                        .. " embedding_model, dimensions, tombstone"
                        .. " FROM (" .. scanned .. ") AS scanned"
                        .. " ORDER BY document_id ASC"
                        .. " LIMIT $1::integer",
                    limit + 1
                )
            end
            local entries = {}
            local tombstoned_ids = {}
            local next_cursor
            local last_id
            for index, row in ipairs(rows) do
                if index > limit then
                    next_cursor = last_id
                    break
                end
                last_id = row.document_id
                if row.tombstone == "t" or row.tombstone == "true" then
                    tombstoned_ids[#tombstoned_ids + 1] = row.document_id
                else
                    local metadata = JSON.decode(row.metadata_json)
                    if type(metadata) ~= "table" then
                        error("PostgreSQL VectorStore returned invalid document metadata", 2)
                    end
                    entries[#entries + 1] = {
                        document = {
                            id = row.document_id,
                            text = row.document_text,
                            metadata = metadata
                        },
                        model = row.embedding_model,
                        dimensions = tonumber(row.dimensions)
                    }
                end
            end
            return {
                entries = entries,
                tombstoned_ids = tombstoned_ids,
                next_cursor = next_cursor
            }
        end)
    end

    function provider:prune_tombstones(call_options)
        local retention, now, _, now_pinned =
            TombstoneRetention.resolve_prune_options(
                call_options, store.tombstone_retention_seconds,
                "PostgreSQL VectorStore")
        return with_store_connection(store, call_options, function(client)
            return Common.transaction(client, function()
                return {
                    pruned = prune_tombstones(
                        client, store, retention, now, now_pinned),
                    backfilled = 0
                }
            end)
        end)
    end

    function provider:close()
        return true
    end

    return provider
end

return PostgresVectorStore
