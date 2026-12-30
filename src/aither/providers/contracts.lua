local ProviderContracts = {}

local CONTRACTS = {
    chat = {
        name = "chat_provider",
        required = { "chat" },
        required_message = "must expose a chat function",
        optional_functions = { "chat_stream", "ready_async" },
        optional_booleans = {
            "supports_worker_transport",
            "supports_tools",
            "supports_structured_output"
        },
        optional_tables = {
            "service_option_allowlist",
            "supported_content_types",
            "top_level_options"
        }
    },
    embedding = {
        name = "embedding_provider",
        required_any = { "embed", "embed_async" },
        required_message = "must expose embed or embed_async",
        optional_functions = {
            "embed",
            "embed_many",
            "embed_async",
            "embed_many_async",
            "ready_async"
        },
        optional_booleans = { "supports_worker_transport" }
    },
    vector_store = {
        name = "vector_store",
        required = { "upsert", "search" },
        required_message = "must expose upsert and search functions",
        optional_functions = {
            "delete", "delete_matching", "scan_entries",
            "prune_tombstones", "close"
        },
        optional_booleans = {
            "supports_metadata_filter", "supports_worker_transport",
            "supports_min_score"
        },
        optional_positive_integers = { "dimensions" },
        optional_positive_numbers = { "tombstone_retention_seconds" }
    },
    session_store = {
        name = "session_store",
        required = { "load", "append_turn", "clear", "delete" },
        required_message = "must expose load, append_turn, clear, and delete functions",
        optional_functions = { "close" }
    }
}

function ProviderContracts.validate(capability, provider)
    local contract = CONTRACTS[capability]
    if not contract then
        return false, "Unsupported provider capability: " .. tostring(capability)
    end
    if type(provider) ~= "table" then
        return false, contract.name .. " must be a table"
    end

    if contract.required_any then
        local found = false
        for _, name in ipairs(contract.required_any) do
            if type(provider[name]) == "function" then
                found = true
                break
            end
        end
        if not found then
            return false, contract.name .. " " .. contract.required_message
        end
    end

    local missing_required = false
    for _, name in ipairs(contract.required or {}) do
        if type(provider[name]) ~= "function" then
            missing_required = true
            break
        end
    end
    if missing_required then
        return false, contract.name .. " " .. contract.required_message
    end

    for _, name in ipairs(contract.optional_functions or {}) do
        if provider[name] ~= nil and type(provider[name]) ~= "function" then
            return false, contract.name .. "." .. name
                .. " must be a function when provided"
        end
    end
    for _, name in ipairs(contract.optional_booleans or {}) do
        if provider[name] ~= nil and type(provider[name]) ~= "boolean" then
            return false, contract.name .. "." .. name
                .. " must be a boolean when provided"
        end
    end
    for _, name in ipairs(contract.optional_positive_integers or {}) do
        if provider[name] ~= nil
            and not (type(provider[name]) == "number"
                and provider[name] > 0
                and provider[name] == math.floor(provider[name])) then
            return false, contract.name .. "." .. name
                .. " must be a positive integer when provided"
        end
    end
    for _, name in ipairs(contract.optional_positive_numbers or {}) do
        if provider[name] ~= nil
            and not (type(provider[name]) == "number"
                and provider[name] > 0
                and provider[name] < math.huge) then
            return false, contract.name .. "." .. name
                .. " must be a finite positive number when provided"
        end
    end
    for _, name in ipairs(contract.optional_tables or {}) do
        if provider[name] ~= nil and type(provider[name]) ~= "table" then
            return false, contract.name .. "." .. name
                .. " must be a table when provided"
        end
    end

    return true
end

return ProviderContracts
