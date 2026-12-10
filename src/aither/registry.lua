local Validation = require("aither.utils.validation")

local Registry = {}
Registry.__index = Registry

local function valid_name(name)
    if type(name) ~= "string" or #name < 1 or #name > 64 then
        return false
    end
    local first = string.byte(name, 1)
    if first == nil or first < string.byte("a") or first > string.byte("z") then
        return false
    end
    for index = 2, #name do
        local byte = string.byte(name, index)
        local lowercase = byte >= string.byte("a") and byte <= string.byte("z")
        local digit = byte >= string.byte("0") and byte <= string.byte("9")
        if not lowercase
            and not digit
            and byte ~= string.byte("_")
            and byte ~= string.byte(".")
            and byte ~= string.byte("-") then
            return false
        end
    end
    return true
end

function Registry.new(kind)
    if not Validation.is_non_empty_string(kind) then
        error("Registry kind must be a non-empty string", 2)
    end
    return setmetatable({
        kind = kind,
        entries = {},
        frozen = false
    }, Registry)
end

function Registry:freeze()
    self.frozen = true
end

function Registry:has(name)
    return self.entries[name] ~= nil
end

--- Return the entry for name, or nil when it is not registered.
function Registry:find(name)
    return self.entries[name]
end

function Registry:register(name, entry)
    if self.frozen then
        error("registry_frozen: " .. self.kind .. " registry is frozen", 2)
    end
    if not valid_name(name) then
        error("registry_invalid_name: invalid " .. self.kind .. " registry name '" .. tostring(name) .. "'", 2)
    end
    if type(entry) ~= "table" then
        error("registry_invalid_entry: " .. self.kind .. " '" .. name .. "' must be a table", 2)
    end
    if self.entries[name] ~= nil then
        error("registry_duplicate: " .. self.kind .. " '" .. name .. "' is already registered", 2)
    end
    self.entries[name] = entry
    return entry
end

function Registry:get(name)
    local entry = self.entries[name]
    if entry == nil then
        local names = self:list()
        error(
            "registry_unknown: unknown "
                .. self.kind .. " '" .. tostring(name)
                .. "' (registered: " .. table.concat(names, ", ") .. ")",
            2
        )
    end
    return entry
end

function Registry:list()
    local names = {}
    for name in pairs(self.entries) do
        names[#names + 1] = name
    end
    table.sort(names)
    return names
end

return Registry
