local JSON = require("aither.codecs.json")
local Common = require("aither.providers.postgres.common")

local PostgresVectorStore = {}
local MAX_INDEXED_DIMENSIONS = 2000

local function is_finite_number(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
end

local function validate_vector(vector, expected_dimensions)
    if type(vector) ~= "table" or #vector ~= expected_dimensions then
        error("PostgreSQL VectorStore vector has an invalid dimension", 3)
    end
    local count = 0
    for index, value in pairs(vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > expected_dimensions
            or not is_finite_number(value) then
            error("PostgreSQL VectorStore vector must be a dense finite numeric array", 3)
        end
        count = count + 1
    end
    if count ~= expected_dimensions then
        error("PostgreSQL VectorStore vector must be a dense finite numeric array", 3)
    end

    local values = {}
    local magnitude_squared = 0
    for index = 1, expected_dimensions do
        values[index] = string.format("%.17g", vector[index])
        magnitude_squared = magnitude_squared + vector[index] * vector[index]
    end
    if not is_finite_number(magnitude_squared) then
        error("PostgreSQL VectorStore vector magnitude must be finite", 3)
    end
    if magnitude_squared == 0 then
        error("PostgreSQL VectorStore cosine vectors cannot be zero vectors", 3)
    end
    return "[" .. table.concat(values, ",") .. "]"
end

local function validate_model(model)
    if type(model) ~= "string" or model:match("^%s*$") then
        error("PostgreSQL VectorStore model must be a non-empty string", 3)
    end
end

local function normalize_document(document)
    if type(document) ~= "table"
        or type(document.id) ~= "string"
        or document.id:match("^%s*$")
        or type(document.text) ~= "string"
        or document.text:match("^%s*$") then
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
    local dimensions = options.dimensions
    Common.validate_positive_integer(dimensions, "PostgreSQL VectorStore dimensions")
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
        dimensions = dimensions,
        component = "vectors:" .. table_name .. ":" .. dimensions
    }
end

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
    if not columns[1]
        or columns[1].vector_type ~= "vector(" .. store.dimensions .. ")" then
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
    local provider = {}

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
        if type(call_options) ~= "table"
            or not is_finite_number(call_options.limit)
            or call_options.limit % 1 ~= 0
            or call_options.limit < 1 then
            error("PostgreSQL VectorStore search limit must be a positive integer", 2)
        end
        if call_options.dimensions ~= store.dimensions then
            error("PostgreSQL VectorStore query dimension does not match the collection", 2)
        end
        validate_model(call_options.model)
        local query_vector = validate_vector(vector, store.dimensions)

        return with_store_connection(store, call_options, function(client)
            local rows = Common.query(
                client,
                [[
                    SELECT document_id, document_text,
                           metadata::text AS metadata_json,
                           1 - (embedding <=> $1::vector) AS score
                    FROM ]] .. store.table .. [[
                    WHERE embedding_model = $2 AND dimensions = $3::integer
                    ORDER BY embedding <=> $1::vector ASC, document_id ASC
                    LIMIT $4::integer
                ]],
                query_vector,
                call_options.model,
                store.dimensions,
                call_options.limit
            )
            local results = {}
            for index, row in ipairs(rows) do
                local score = tonumber(row.score)
                if not is_finite_number(score) then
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

    function provider:delete(document_ids, call_options)
        local count = Common.validate_dense_array(
            document_ids,
            "PostgreSQL VectorStore document IDs"
        )
        local seen_ids = {}
        for index = 1, count do
            local id = document_ids[index]
            if type(id) ~= "string" or id:match("^%s*$") then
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
                for _, id in ipairs(document_ids) do
                    local result = Common.query(
                        client,
                        "DELETE FROM " .. store.table
                            .. " WHERE document_id = $1",
                        id
                    )
                    deleted = deleted + tonumber(result.affected_rows or 0)
                end
                return deleted
            end)
        end)
    end

    function provider:close()
        return true
    end

    return provider
end

return PostgresVectorStore
