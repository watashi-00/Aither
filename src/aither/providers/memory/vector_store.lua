local Validation = require("aither.utils.validation")
local MetadataFilter = require("aither.providers.commons.metadata_filter")
local Cancellation = require("aither.transport.cancellation")
local TombstoneRetention = require(
    "aither.providers.commons.tombstone_retention")

local MemoryVectorStore = {}
local DEFAULT_MAX_DOCUMENTS = 10000

local function vector_dimensions(vector)
    if type(vector) ~= "table" then
        return nil
    end
    local is_dense, dimensions = Validation.is_dense_array(vector)
    if not is_dense then
        return nil
    end
    if dimensions == 0 then
        return nil
    end
    local is_zero = true
    for index = 1, dimensions do
        if not Validation.is_finite_number(vector[index]) then
            return nil
        end
        if vector[index] ~= 0 then
            is_zero = false
        end
    end
    -- Zero vectors are invalid in every built-in store: the cosine
    -- stores (PostgreSQL, Qdrant) reject them because a zero vector
    -- has no direction, and this store follows the same contract in
    -- both similarity modes instead of ranking them with score 0.
    if is_zero then
        return nil
    end
    return dimensions
end

local function dot_product(left, right)
    if #left ~= #right then
        error("In-memory VectorStore cannot compare vectors with different dimensions", 2)
    end

    local score = 0
    for index = 1, #left do
        score = score + left[index] * right[index]
    end
    return score
end

local function normalize_vector(vector)
    local scale = 0
    for index = 1, #vector do
        scale = math.max(scale, math.abs(vector[index]))
    end
    if scale == 0 then
        local zero_vector = {}
        for index = 1, #vector do
            zero_vector[index] = 0
        end
        return zero_vector
    end

    local scaled_norm = 0
    for index = 1, #vector do
        local scaled_value = vector[index] / scale
        scaled_norm = scaled_norm + scaled_value * scaled_value
    end
    local norm = math.sqrt(scaled_norm)
    local normalized = {}
    for index = 1, #vector do
        normalized[index] = (vector[index] / scale) / norm
    end
    return normalized
end

local function is_better_result(left, right)
    if left.score == right.score then
        return left.document.id < right.document.id
    end
    return left.score > right.score
end

local function is_worse_result(left, right)
    return is_better_result(right, left)
end

local function heap_push_worst_first(heap, result)
    heap[#heap + 1] = result
    local index = #heap
    while index > 1 do
        local parent = math.floor(index / 2)
        if not is_worse_result(heap[index], heap[parent]) then
            break
        end
        heap[index], heap[parent] = heap[parent], heap[index]
        index = parent
    end
end

local function heap_replace_worst(heap, result)
    heap[1] = result
    local index = 1
    while true do
        local left = index * 2
        local right = left + 1
        local worst = index
        if left <= #heap and is_worse_result(heap[left], heap[worst]) then
            worst = left
        end
        if right <= #heap and is_worse_result(heap[right], heap[worst]) then
            worst = right
        end
        if worst == index then
            return
        end
        heap[index], heap[worst] = heap[worst], heap[index]
        index = worst
    end
end

function MemoryVectorStore.new(options)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("In-memory VectorStore options must be a table", 2)
    end
    local max_documents = options.max_documents
    if max_documents == nil then
        max_documents = DEFAULT_MAX_DOCUMENTS
    end
    if not Validation.is_positive_integer(max_documents) then
        error("In-memory VectorStore max_documents must be a positive integer", 2)
    end
    local similarity = options.similarity
    if similarity == nil then
        similarity = "dot"
    end
    if similarity ~= "dot" and similarity ~= "cosine" then
        error("In-memory VectorStore similarity must be 'dot' or 'cosine'", 2)
    end
    local tombstone_retention = TombstoneRetention.validate_retention(
        options.tombstone_retention_seconds, "In-memory VectorStore")
    if options.clock ~= nil and type(options.clock) ~= "function" then
        error("In-memory VectorStore clock must be a function", 2)
    end
    local clock = options.clock or os.time

    local entries_by_id = {}
    local entry_count = 0
    -- IDs deleted from this store. A tombstone keeps a source
    -- migration rerun from resurrecting an ID deleted only from the
    -- target; an explicit upsert of the ID clears it. Tombstones are
    -- not documents: search never returns them and they do not count
    -- against max_documents. Each tombstone carries its deletion
    -- time; expired ones are pruned automatically on writes and on
    -- demand, never inside the retention window.
    local tombstones_by_id = {}
    local last_prune_at

    local function prune_tombstones(retention, now)
        local cutoff = now - retention
        local pruned = 0
        local backfilled = 0
        for id, deleted_at in pairs(tombstones_by_id) do
            if type(deleted_at) ~= "number" then
                -- Tombstone recorded before timestamps existed:
                -- backfill it with the current time instead of
                -- dropping it, so the retention window starts now.
                tombstones_by_id[id] = now
                backfilled = backfilled + 1
            elseif deleted_at <= cutoff then
                tombstones_by_id[id] = nil
                pruned = pruned + 1
            end
        end
        last_prune_at = now
        return { pruned = pruned, backfilled = backfilled }
    end

    local function prune_expired_tombstones()
        local now = clock()
        if last_prune_at ~= nil
            and now - last_prune_at
                < TombstoneRetention.PRUNE_INTERVAL_SECONDS then
            return
        end
        prune_tombstones(tombstone_retention, now)
    end

    return {
        supports_metadata_filter = true,
        supports_min_score = true,
        tombstone_retention_seconds = tombstone_retention,
        -- No fixed dimensions: entries carry their model and dimensions
        -- and search only compares vectors from the same embedding
        -- space, so an embedding model change can be reindexed in place
        -- even when the new model returns a different dimension count.
        -- Synchronous in-memory work cannot be interrupted mid-call;
        -- cancellation is honored at entry, before any mutation, and
        -- the Runtime checks again between batches.
        upsert = function(_, entries, options)
            Cancellation.check(options, "In-memory VectorStore")
            prune_expired_tombstones()
            for _, entry in ipairs(entries) do
                if type(entry) ~= "table" then
                    return false, "invalid_entry"
                end
                local entry_dimensions = vector_dimensions(entry.vector)
                if not entry_dimensions then
                    return false, "invalid_vector"
                end
                if type(entry.document) ~= "table"
                    or not Validation.is_non_empty_string(entry.document.id)
                    or not Validation.is_non_empty_string(entry.model)
                    or entry.dimensions ~= entry_dimensions then
                    return false, "invalid_entry"
                end
            end

            local new_ids = {}
            local new_count = 0
            for _, entry in ipairs(entries) do
                local id = entry.document.id
                if entries_by_id[id] == nil and not new_ids[id] then
                    new_ids[id] = true
                    new_count = new_count + 1
                end
            end
            if entry_count + new_count > max_documents then
                return false, "VECTOR_STORE_CAPACITY_EXCEEDED"
            end

            for _, entry in ipairs(entries) do
                tombstones_by_id[entry.document.id] = nil
                if entries_by_id[entry.document.id] == nil then
                    entry_count = entry_count + 1
                end
                if similarity == "cosine" then
                    entries_by_id[entry.document.id] = {
                        document = entry.document,
                        vector = normalize_vector(entry.vector),
                        model = entry.model,
                        dimensions = entry.dimensions
                    }
                else
                    entries_by_id[entry.document.id] = entry
                end
            end
        end,
        search = function(_, vector, options)
            Cancellation.check(options, "In-memory VectorStore")
            options = options or {}
            local query_dimensions = vector_dimensions(vector)
            if not query_dimensions then
                error("In-memory VectorStore search vector is invalid "
                    .. "or a zero vector", 2)
            end
            if type(options) ~= "table"
                or not Validation.is_positive_integer(options.limit) then
                error("In-memory VectorStore search options are invalid", 2)
            end
            if (options.model == nil) ~= (options.dimensions == nil)
                or (options.model ~= nil
                    and (not Validation.is_non_empty_string(options.model)
                        or not Validation.is_positive_integer(options.dimensions)
                        or options.dimensions ~= query_dimensions)) then
                error("In-memory VectorStore embedding filter is invalid", 2)
            end
            if options.min_score ~= nil
                and not Validation.is_finite_number(options.min_score) then
                error("In-memory VectorStore min_score must be a "
                    .. "finite number", 2)
            end
            local filter = MetadataFilter.validate(
                options.filter, "In-memory VectorStore")
            local query_vector = similarity == "cosine"
                and normalize_vector(vector)
                or vector
            local results = {}
            local result_count = 0
            for _, entry in pairs(entries_by_id) do
                if entry.dimensions == query_dimensions
                    and (options.model == nil
                    or (entry.model == options.model
                        and entry.dimensions == options.dimensions))
                    and MetadataFilter.matches(entry.document.metadata, filter) then
                    local score = dot_product(query_vector, entry.vector)
                    -- Inclusive threshold, applied before the limit
                    -- heap so below-threshold entries never consume
                    -- a result slot.
                    if options.min_score == nil
                        or score >= options.min_score then
                        local result = {
                            document = entry.document,
                            score = score
                        }
                        if result_count < options.limit then
                            heap_push_worst_first(results, result)
                            result_count = result_count + 1
                        elseif is_better_result(result, results[1]) then
                            heap_replace_worst(results, result)
                        end
                    end
                end
            end

            table.sort(results, is_better_result)
            return results
        end,
        delete_matching = function(_, filter, options)
            Cancellation.check(options, "In-memory VectorStore")
            prune_expired_tombstones()
            local normalized = MetadataFilter.validate(
                filter, "In-memory VectorStore")
            if normalized == nil then
                error("In-memory VectorStore delete_matching requires a filter", 2)
            end
            local exclude_ids = options and options.exclude_ids or {}
            local deleted = 0
            for id, entry in pairs(entries_by_id) do
                if not exclude_ids[id]
                    and MetadataFilter.matches(entry.document.metadata, normalized) then
                    entries_by_id[id] = nil
                    tombstones_by_id[id] = clock()
                    entry_count = entry_count - 1
                    deleted = deleted + 1
                end
            end
            return deleted
        end,
        delete = function(_, document_ids, options)
            Cancellation.check(options, "In-memory VectorStore")
            prune_expired_tombstones()
            for _, id in ipairs(document_ids) do
                if not Validation.is_non_empty_string(id) then
                    return false, "invalid_document_id"
                end
            end
            local deleted = 0
            for _, id in ipairs(document_ids) do
                if entries_by_id[id] ~= nil then
                    entries_by_id[id] = nil
                    entry_count = entry_count - 1
                    deleted = deleted + 1
                end
                -- Record the tombstone even when the ID was not
                -- present: the delete is the intent, and a later
                -- source migration must not re-add the ID. The
                -- return value still counts only documents removed.
                tombstones_by_id[id] = clock()
            end
            return deleted
        end,
        prune_tombstones = function(_, options)
            Cancellation.check(options, "In-memory VectorStore")
            local retention, now = TombstoneRetention
                .resolve_prune_options(
                    options, tombstone_retention,
                    "In-memory VectorStore")
            return prune_tombstones(retention, now)
        end,
        scan_entries = function(_, options)
            Cancellation.check(options, "In-memory VectorStore")
            options = options or {}
            if type(options) ~= "table"
                or not Validation.is_positive_integer(options.limit) then
                error("In-memory VectorStore scan_entries limit must be "
                    .. "a positive integer", 2)
            end
            if options.cursor ~= nil
                and not Validation.is_non_empty_string(options.cursor) then
                error("In-memory VectorStore scan_entries cursor must be "
                    .. "a non-empty string", 2)
            end
            -- Entries and tombstones share one ID order, one page
            -- limit, and one cursor, so a migration snapshot sees
            -- every ID exactly once across pages.
            local ids = {}
            for id in pairs(entries_by_id) do
                if options.cursor == nil or id > options.cursor then
                    ids[#ids + 1] = id
                end
            end
            for id in pairs(tombstones_by_id) do
                if options.cursor == nil or id > options.cursor then
                    ids[#ids + 1] = id
                end
            end
            table.sort(ids)
            local entries = {}
            local tombstoned_ids = {}
            local next_cursor
            for index, id in ipairs(ids) do
                if index > options.limit then
                    next_cursor = ids[options.limit]
                    break
                end
                local entry = entries_by_id[id]
                if entry then
                    entries[#entries + 1] = {
                        document = entry.document,
                        model = entry.model,
                        dimensions = entry.dimensions
                    }
                else
                    tombstoned_ids[#tombstoned_ids + 1] = id
                end
            end
            return {
                entries = entries,
                tombstoned_ids = tombstoned_ids,
                next_cursor = next_cursor
            }
        end
    }
end

return MemoryVectorStore
