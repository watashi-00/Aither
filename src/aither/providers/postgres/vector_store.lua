local JSON = require("aither.codecs.json")
local Common = require("aither.providers.postgres.common")
local Validation = require("aither.utils.validation")
local MetadataFilter = require("aither.providers.commons.metadata_filter")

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

    local schema = options.schema or "aither"
    local table_name = options.table_name or "vector_documents"
    return {
        raw_options = options,
        schema = schema,
        table_name = table_name,
        table = Common.qualified_table(schema, table_name),
        index = Common.quote_identifier(
            table_name .. "_embedding_hnsw_idx",
            "PostgreSQL index name"
        ),
        model_index = Common.quote_identifier(
            table_name:sub(1, 52) .. "_model_idx",
            "PostgreSQL model index name"
        ),
        dimensions = dimensions,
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

    check_table_dimensions(client, store)
end

-- Read-only counterpart of ensure_schema for scan_entries: verify the
-- table exists at the configured dimensions without creating the
-- extension, schema, table, or indexes as a side effect of a read.
check_table_dimensions = function(client, store, read_only,
    allow_missing)
    local relation = '"' .. store.schema .. '"."' .. store.table_name .. '"'
    local columns = Common.query(
        client,
        [[
            SELECT format_type(attribute.atttypid, attribute.atttypmod) AS vector_type
            FROM pg_attribute AS attribute
            WHERE attribute.attrelid = to_regclass($1)
              AND attribute.attname = 'embedding'
              AND NOT attribute.attisdropped
        ]],
        relation
    )
    if not columns[1] then
        if read_only and allow_missing then
            return false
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
        dimensions = store.dimensions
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
                            .. table.concat(placeholders, ", ") .. ")",
                        JSON.encode(normalized),
                        unpack_values(exclude_ids)
                    )
                else
                    result = Common.query(
                        client,
                        "DELETE FROM " .. store.table
                            .. " WHERE metadata @> $1::jsonb",
                        JSON.encode(normalized)
                    )
                end
                return tonumber(result.affected_rows or 0)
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
            if check_table_dimensions(client, store, true,
                call_options.allow_missing == true) == false then
                return { entries = {} }
            end
            -- Fetch one extra row to know whether another page exists
            -- without a second count query.
            local rows
            if call_options.cursor then
                rows = Common.query(
                    client,
                    [[
                        SELECT document_id, document_text,
                               metadata::text AS metadata_json,
                               embedding_model, dimensions
                        FROM ]] .. store.table .. [[
                        WHERE document_id > $1
                        ORDER BY document_id ASC
                        LIMIT $2::integer
                    ]],
                    call_options.cursor,
                    limit + 1
                )
            else
                rows = Common.query(
                    client,
                    [[
                        SELECT document_id, document_text,
                               metadata::text AS metadata_json,
                               embedding_model, dimensions
                        FROM ]] .. store.table .. [[
                        ORDER BY document_id ASC
                        LIMIT $1::integer
                    ]],
                    limit + 1
                )
            end
            local entries = {}
            local next_cursor
            for index, row in ipairs(rows) do
                if index > limit then
                    next_cursor = entries[limit].document.id
                    break
                end
                local metadata = JSON.decode(row.metadata_json)
                if type(metadata) ~= "table" then
                    error("PostgreSQL VectorStore returned invalid document metadata", 2)
                end
                entries[index] = {
                    document = {
                        id = row.document_id,
                        text = row.document_text,
                        metadata = metadata
                    },
                    model = row.embedding_model,
                    dimensions = tonumber(row.dimensions)
                }
            end
            return { entries = entries, next_cursor = next_cursor }
        end)
    end

    function provider:close()
        return true
    end

    return provider
end

return PostgresVectorStore
