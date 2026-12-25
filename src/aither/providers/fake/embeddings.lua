local Validation = require("aither.utils.validation")
local Cancellation = require("aither.transport.cancellation")

--- Deterministic fake embedding provider for tests.
---
--- Vectors are derived from the input bytes with a fixed hash, so the same
--- text always embeds to the same unit vector with zero network access.
--- The vectors carry no semantic similarity; they exist so retrieval
--- plumbing (indexing, storage, search wiring) can be tested offline, not
--- to evaluate embedding quality.
local FakeEmbeddings = {}
FakeEmbeddings.__index = FakeEmbeddings

local PROVIDER_NAME = "Fake embedding provider"
local DEFAULT_DIMENSIONS = 8
local MAX_DIMENSIONS = 8192

local OPTION_NAMES = {
    model = true,
    dimensions = true
}

---@class FakeEmbeddingProviderOptions
---@field model string?
---@field dimensions integer? Vector size (default 8).

---@param options FakeEmbeddingProviderOptions
---@return table
function FakeEmbeddings.new(options)
    options = options or {}
    if type(options) ~= "table" then
        error(PROVIDER_NAME .. " options must be a table", 2)
    end
    for key in pairs(options) do
        if not OPTION_NAMES[key] then
            error(
                PROVIDER_NAME .. " does not support option '"
                    .. tostring(key) .. "'",
                2
            )
        end
    end
    if options.model ~= nil
        and not Validation.is_non_empty_string(options.model) then
        error(PROVIDER_NAME .. " model must be a non-empty string", 2)
    end
    local dimensions = options.dimensions or DEFAULT_DIMENSIONS
    if not Validation.is_positive_integer(dimensions)
        or dimensions > MAX_DIMENSIONS then
        error(
            PROVIDER_NAME .. " dimensions must be a positive integer no "
                .. "greater than " .. MAX_DIMENSIONS,
            2
        )
    end
    return setmetatable({
        model = options.model or "fake-embedding-model",
        dimensions = dimensions,
        supports_worker_transport = false
    }, FakeEmbeddings)
end

local function embed_text(dimensions, input)
    -- FNV-1a style mixing per dimension: deterministic across runs, Lua
    -- states, and SDKs because it depends only on the input bytes.
    local vector = {}
    local norm = 0
    for dimension = 1, dimensions do
        local hash = 2166136261 + dimension * 16777619
        for index = 1, #input do
            hash = (hash ~ input:byte(index)) * 16777619
            hash = hash & 0xffffffff
        end
        local value = (hash % 2000) / 1000 - 1
        vector[dimension] = value
        norm = norm + value * value
    end
    norm = math.sqrt(norm)
    if norm > 0 then
        for dimension = 1, dimensions do
            vector[dimension] = vector[dimension] / norm
        end
    end
    return vector
end

---@param input string
---@return table
function FakeEmbeddings:embed(input, options)
    Cancellation.check(options, PROVIDER_NAME)
    if type(input) ~= "string" then
        error(PROVIDER_NAME .. " input must be a string", 2)
    end
    return {
        vector = embed_text(self.dimensions, input),
        model = self.model,
        dimensions = self.dimensions
    }
end

---@param inputs string[]
---@return table[]
function FakeEmbeddings:embed_many(inputs, options)
    if type(inputs) ~= "table" then
        error(PROVIDER_NAME .. " inputs must be an array of strings", 2)
    end
    local results = {}
    for index, input in ipairs(inputs) do
        -- Checked per item so a cancelled batch stops instead of
        -- embedding the remaining inputs.
        Cancellation.check(options, PROVIDER_NAME)
        results[index] = self:embed(input, options)
    end
    return results
end

---@return boolean
function FakeEmbeddings:ready_async()
    return true
end

return FakeEmbeddings
