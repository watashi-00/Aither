local Extensions = {}
local ExtensionManager = {}
ExtensionManager.__index = ExtensionManager

local LocalSource = require("aither.core.extensions.sources.local")
local LuaRocksSource = require("aither.core.extensions.sources.luarocks")
local Validation = require("aither.utils.validation")
local Functions = require("aither.core.extensions.functions")

-- Current extension compatibility level. Adding new extension-facing API
-- does not raise this value; altering or removing existing extension-facing
-- API does. An extension declaring a lower compatibility is deprecated but
-- still loads and remains supported, with an explicit warning in its load
-- metadata. An extension declaring a higher compatibility requires a newer
-- Runtime and is rejected.
local COMPATIBILITY_VERSION = 1

local function join_path(directory, path)
    if directory:sub(-1) == "/" or directory:sub(-1) == "\\" then
        return directory .. path
    end
    return directory .. "/" .. path
end

local function load_lua_file(path, description, environment)
    local chunk, load_error
    if environment then
        chunk, load_error = loadfile(path, "t", environment)
    else
        chunk, load_error = loadfile(path)
    end
    if not chunk then
        error("Could not load " .. description .. ": " .. tostring(load_error), 0)
    end

    local ok, value = pcall(chunk)
    if not ok then
        error("Error while loading " .. description .. ": " .. tostring(value), 0)
    end
    return value
end

local function validate_entrypoint(entrypoint)
    if not Validation.is_non_empty_string(entrypoint) then
        error("Extension manifest requires a non-empty entrypoint", 3)
    end

    if entrypoint:sub(1, 1) == "."
        or entrypoint:sub(-1) == "."
        or entrypoint:find("..", 1, true)
        or entrypoint:find("[^%w_%.]") then
        error("Extension entrypoint must be a dotted Lua module name", 3)
    end
    for segment in entrypoint:gmatch("[^%.]+") do
        if not segment:match("^[%a_][%w_]*$") then
            error("Extension entrypoint must be a dotted Lua module name", 3)
        end
    end
    return entrypoint
end

local function valid_extension_name(name)
    return Validation.is_non_empty_string(name)
        and name:match("^[%a][%w%._%-]*$") ~= nil
end

local function validate_string_array(value, description)
    if type(value) ~= "table" then
        error(description .. " must be an array of non-empty strings", 3)
    end

    local count = 0
    for key, item in next, value do
        if not Validation.is_positive_integer(key) then
            error(description .. " must be a dense array of non-empty strings", 3)
        end
        count = count + 1
        if not Validation.is_non_empty_string(item) then
            error(description .. " must contain only non-empty strings", 3)
        end
    end
    if count ~= rawlen(value) then
        error(description .. " must be a dense array of non-empty strings", 3)
    end
    return value
end

-- Validates the three manifest versions: the extension's own version, the
-- Aither version it targets (aither_version, informational), and its integer
-- compatibility level, which is the value that gates loading. Returns the
-- compatibility info carried into load metadata.
local function validate_manifest_versions(manifest, name)
    if rawget(manifest, "aither_api") ~= nil then
        error(
            "Extension manifest field aither_api is no longer supported; "
                .. "declare aither_version and compatibility instead",
            3
        )
    end
    if not Validation.is_non_empty_string(rawget(manifest, "version")) then
        error("Extension manifest requires a version", 3)
    end
    local aither_version = rawget(manifest, "aither_version")
    if not Validation.is_non_empty_string(aither_version) then
        error(
            "Extension manifest requires aither_version, the Aither version "
                .. "the extension targets",
            3
        )
    end
    local compatibility = rawget(manifest, "compatibility")
    if not Validation.is_non_negative_integer(compatibility) then
        error(
            "Extension manifest compatibility must be a non-negative integer",
            3
        )
    end
    if compatibility > COMPATIBILITY_VERSION then
        error(
            "Extension " .. name
                .. " requires Aither compatibility " .. compatibility
                .. ", but this Runtime provides compatibility "
                .. COMPATIBILITY_VERSION
                .. "; update Aither to load this extension",
            3
        )
    end

    local deprecated = compatibility < COMPATIBILITY_VERSION
    local warning
    if deprecated then
        warning = "Extension " .. name
            .. " targets Aither compatibility " .. compatibility
            .. ", which is deprecated; this Runtime provides compatibility "
            .. COMPATIBILITY_VERSION
            .. ". The extension still loads and remains supported, but it "
            .. "should be updated to compatibility "
            .. COMPATIBILITY_VERSION .. "."
    end
    return {
        aither_version = aither_version,
        compatibility = compatibility,
        deprecated = deprecated,
        warning = warning
    }
end

local function validate_manifest(manifest)
    if type(manifest) ~= "table" then
        error("Extension manifest must return a table", 3)
    end
    local name = rawget(manifest, "name")
    if not valid_extension_name(name) then
        error("Extension manifest name must be a valid extension identifier", 3)
    end
    local compatibility_info = validate_manifest_versions(manifest, name)

    local requires = rawget(manifest, "requires")
    if requires ~= nil then
        validate_string_array(requires, "Extension manifest requires")
    end

    local provides = rawget(manifest, "provides")
    if provides ~= nil then
        if type(provides) ~= "table" then
            error("Extension manifest provides must be a table", 3)
        end
        for capability, names in next, provides do
            if type(capability) ~= "string"
                or not capability:match("^[%a][%w_]*$") then
                error("Extension manifest capability names must be valid identifiers", 3)
            end
            validate_string_array(
                names,
                "Extension manifest capability " .. capability
            )
            local seen_names = {}
            for index = 1, rawlen(names) do
                local provided_name = rawget(names, index)
                if not valid_extension_name(provided_name) then
                    error(
                        "Extension capability names must be valid identifiers",
                        3
                    )
                end
                if seen_names[provided_name] then
                    error(
                        "Extension capability names must not contain duplicates",
                        3
                    )
                end
                seen_names[provided_name] = true
            end
        end
    end

    local functions_module = rawget(manifest, "functions")
    if functions_module ~= nil then
        -- The declaration file is named like the entrypoint: a dotted
        -- module name relative to the extension package.
        local ok, validated = pcall(validate_entrypoint, functions_module)
        if not ok then
            error(
                "Extension manifest functions must be a dotted Lua module name",
                3
            )
        end
        functions_module = validated
    end

    return validate_entrypoint(rawget(manifest, "entrypoint")),
        compatibility_info,
        functions_module
end

local function package_path_prefix(extension_path)
    local normalized = extension_path:gsub("\\", "/")
    if normalized:find("?", 1, true) or normalized:find(";", 1, true) then
        error("Extension path must not contain '?' or ';'", 3)
    end
    if normalized:sub(-1) ~= "/" then
        normalized = normalized .. "/"
    end
    return normalized .. "?.lua;" .. normalized .. "?/init.lua;"
end

-- Runs callback with the given search path prefixes prepended and
-- restores package.path and package.cpath afterwards, on success and
-- on failure. Extension directories and LuaRocks trees are on the
-- search path only while extension code runs (loading, operation
-- invocation, shutdown, provider resolution at start), never
-- permanently after a load, so one extension cannot shadow another
-- extension's or the host's modules outside its own calls. Modules
-- already required stay in package.loaded, as Lua caches them.
local function with_search_paths(path_prefix, cpath_prefix, callback)
    local previous_path = package.path
    local previous_cpath = package.cpath
    if path_prefix and path_prefix ~= "" then
        package.path = path_prefix .. package.path
    end
    if cpath_prefix and cpath_prefix ~= "" then
        package.cpath = cpath_prefix .. package.cpath
    end
    local results = table.pack(pcall(callback))
    package.path = previous_path
    package.cpath = previous_cpath
    if not results[1] then
        error(results[2], 0)
    end
    return table.unpack(results, 2, results.n)
end

local function extension_directory(manifest_path)
    local normalized = manifest_path:gsub("\\", "/")
    if normalized:match("[^/]+$") ~= "manifest.lua" then
        error("Extension path must point to a manifest.lua file", 3)
    end

    local directory = normalized:match("^(.*)/[^/]+$") or "."
    if directory == "" and normalized:sub(1, 1) == "/" then
        return "/"
    end
    return directory
end

---@class AitherExtensionManager
---@field runtime AitherRuntime
---@field extensions table<string, AitherLoadedExtension>
---@field order string[]
---@field load fun(self: AitherExtensionManager, manifest_path: string, config: table?): table
---@field load_all fun(self: AitherExtensionManager, options: table): table[]
---@field invoke fun(self: AitherExtensionManager, name: string, method: string, arguments: table?): any
---@field shutdown_all fun(self: AitherExtensionManager): string?

---@class AitherLoadedExtension
---@field manifest table
---@field definition table
---@field instance table

---@param runtime AitherRuntime
---@return AitherExtensionManager
function Extensions.new(runtime)
    return setmetatable({
        runtime = runtime,
        extensions = {},
        order = {},
        records = {}
    }, ExtensionManager)
end

-- Runs callback with every loaded extension's search paths applied,
-- most recently loaded first, as they were when loading left them
-- prepended. Used for provider resolution during Runtime start.
function ExtensionManager:with_package_paths(callback)
    local path_prefix = ""
    local cpath_prefix = ""
    for _, name in ipairs(self.order) do
        local loaded = self.extensions[name]
        if loaded then
            path_prefix = (loaded.package_path_prefix or "") .. path_prefix
            cpath_prefix = (loaded.package_cpath_prefix or "") .. cpath_prefix
        end
    end
    return with_search_paths(path_prefix, cpath_prefix, callback)
end

local function load_extension(
    self,
    manifest_path,
    config,
    provided_manifest,
    provided_validation,
    module_name,
    dependencies_resolved,
    source_prefixes
)
    if not Validation.is_non_empty_string(manifest_path) then
        error("Extension manifest path must be a non-empty string", 2)
    end
    if config ~= nil and type(config) ~= "table" then
        error("Extension configuration must be a table", 2)
    end

    local directory = extension_directory(manifest_path)
    local directory_prefix = package_path_prefix(directory)
    local source_path_prefix = source_prefixes
        and source_prefixes.path or ""
    local source_cpath_prefix = source_prefixes
        and source_prefixes.cpath or ""
    local loaded_path_prefix = directory_prefix .. source_path_prefix
    return with_search_paths(
        loaded_path_prefix,
        source_cpath_prefix,
        function()
            local manifest = provided_manifest
            if manifest == nil then
                manifest = load_lua_file(
                    manifest_path,
                    "extension manifest",
                    {}
                )
            end
            local entrypoint, compatibility_info, functions_module
            if provided_validation then
                entrypoint = provided_validation.entrypoint
                compatibility_info = provided_validation.compatibility_info
                functions_module = provided_validation.functions_module
            else
                entrypoint, compatibility_info, functions_module =
                    validate_manifest(manifest)
            end
            local name = rawget(manifest, "name")
            if not dependencies_resolved
                and rawlen(rawget(manifest, "requires") or {}) > 0 then
                error(
                    "Extensions with dependencies must be loaded through load_extensions",
                    0
                )
            end
            if self.extensions[name] then
                error("Extension is already loaded: " .. name, 0)
            end

            local functions_declaration
            if functions_module then
                local raw_declaration
                if module_name then
                    local loaded, value = pcall(
                        require,
                        module_name .. "." .. functions_module
                    )
                    if not loaded then
                        error(
                            "Could not load extension function declaration: "
                                .. tostring(value),
                            0
                        )
                    end
                    raw_declaration = value
                else
                    local functions_path =
                        functions_module:gsub("%.", "/") .. ".lua"
                    raw_declaration = load_lua_file(
                        join_path(directory, functions_path),
                        "extension function declaration",
                        {}
                    )
                end
                functions_declaration = Functions.validate_declaration(
                    raw_declaration,
                    name
                )
            end

            local definition
            if module_name then
                local entrypoint_module = entrypoint == "init"
                    and module_name
                    or module_name .. "." .. entrypoint
                local loaded, value = pcall(require, entrypoint_module)
                if not loaded then
                    error("Could not load extension entrypoint: " .. tostring(value), 0)
                end
                definition = value
            else
                local entrypoint_path = entrypoint:gsub("%.", "/") .. ".lua"
                definition = load_lua_file(
                    join_path(directory, entrypoint_path),
                    "extension entrypoint"
                )
            end
            if type(definition) ~= "table" or type(definition.initialize) ~= "function" then
                error("Extension entrypoint must return a table with initialize(runtime, config)", 0)
            end
            if definition.shutdown ~= nil and type(definition.shutdown) ~= "function" then
                error("Extension shutdown must be a function when provided", 0)
            end
            if definition.start ~= nil and type(definition.start) ~= "function" then
                error("Extension start must be a function when provided", 0)
            end

            -- Registration is transactional across initialize and
            -- start: a failure at any point after initialize begins
            -- (initialize itself, instance validation, a missing
            -- declared function, start) shuts the instance down when
            -- one was returned and restores the registration snapshot,
            -- so no provider, tool, token counter, hook or event
            -- callback the extension registered remains and the load
            -- can be retried once the cause is fixed.
            local snapshot = self.runtime:_snapshot_registrations()
            local instance
            local load_ok, load_error = pcall(function()
                local initialized, result = pcall(
                    definition.initialize,
                    self.runtime,
                    config or {}
                )
                if not initialized then
                    error(
                        "Extension initialization failed for " .. name
                            .. ": " .. tostring(result),
                        0
                    )
                end
                instance = result
                if type(instance) ~= "table" then
                    error(
                        "Extension initialize must return a table of"
                            .. " operations",
                        0
                    )
                end
                for method, operation in pairs(instance) do
                    if type(method) ~= "string"
                        or type(operation) ~= "function" then
                        error(
                            "Extension operations must be named functions",
                            0
                        )
                    end
                end
                if functions_declaration then
                    for method in pairs(functions_declaration) do
                        if type(instance[method]) ~= "function" then
                            error(
                                "Extension " .. name
                                    .. " declares function " .. method
                                    .. " but does not provide it",
                                0
                            )
                        end
                    end
                end
                if definition.start then
                    local started, start_error = pcall(
                        definition.start,
                        instance,
                        self.runtime
                    )
                    if not started then
                        error(
                            "Extension start failed for " .. name .. ": "
                                .. tostring(start_error),
                            0
                        )
                    end
                end
            end)
            if not load_ok then
                if type(instance) == "table" and definition.shutdown then
                    pcall(definition.shutdown, instance, self.runtime)
                end
                self.runtime:_restore_registrations(snapshot)
                error(load_error, 0)
            end

            local metadata = {
                name = name,
                version = rawget(manifest, "version"),
                aither_version = compatibility_info.aither_version,
                compatibility = compatibility_info.compatibility,
                deprecated = compatibility_info.deprecated,
                warning = compatibility_info.warning,
                state = "STARTED",
                functions = functions_declaration
            }
            self.extensions[name] = {
                manifest = manifest,
                definition = definition,
                instance = instance,
                functions = functions_declaration,
                metadata = metadata,
                package_path_prefix = loaded_path_prefix,
                package_cpath_prefix = source_cpath_prefix
            }
            self.order[#self.order + 1] = name
            self.records[#self.records + 1] = metadata
            return metadata
        end)
end

---@param manifest_path string
---@param config table?
---@return table
function ExtensionManager:load(manifest_path, config)
    return load_extension(self, manifest_path, config)
end

local function normalize_load_options(options)
    if type(options) ~= "table" then
        error("Extension loading options must be a table", 3)
    end

    local allowed_options = {
        sources = true,
        enabled = true,
        config = true,
        source_precedence = true
    }
    for key in next, options do
        if not allowed_options[key] then
            error("Unknown extension loading option: " .. tostring(key), 3)
        end
    end

    local sources = rawget(options, "sources")
    if type(sources) ~= "table" then
        error("Extension loading options require a sources array", 3)
    end
    local source_count = 0
    for key in next, sources do
        if not Validation.is_positive_integer(key) then
            error("Extension sources must be a dense array", 3)
        end
        source_count = source_count + 1
    end
    if source_count ~= rawlen(sources) then
        error("Extension sources must be a dense array", 3)
    end

    local normalized_sources = {}
    for index = 1, rawlen(sources) do
        local source = rawget(sources, index)
        if type(source) ~= "table" then
            error("Extension source must be a table", 3)
        end
        local source_type = rawget(source, "type")
        local allowed_source_options
        if source_type == "local" then
            allowed_source_options = { type = true, path = true }
        elseif source_type == "luarocks" then
            allowed_source_options = {
                type = true,
                tree = true,
                namespace = true,
                load_all = true
            }
        else
            error("Unsupported extension source type: " .. tostring(source_type), 3)
        end
        for source_key in next, source do
            if not allowed_source_options[source_key] then
                error("Unknown extension source option: " .. tostring(source_key), 3)
            end
        end
        if source_type == "local" then
            local path = rawget(source, "path")
            if not Validation.is_non_empty_string(path) then
                error("Local extension source requires a non-empty path", 3)
            end
            normalized_sources[#normalized_sources + 1] = {
                type = source_type,
                path = path,
                allow_missing = false
            }
        else
            local tree = rawget(source, "tree")
            if not Validation.is_non_empty_string(tree) then
                error("LuaRocks extension source requires a non-empty tree path", 3)
            end
            local namespace = rawget(source, "namespace") or "aither.extensions"
            if type(namespace) ~= "string" or namespace == "" then
                error("LuaRocks extension namespace must be a non-empty string", 3)
            end
            local load_all = rawget(source, "load_all")
            if load_all ~= nil and type(load_all) ~= "boolean" then
                error("LuaRocks source load_all must be a boolean", 3)
            end
            normalized_sources[#normalized_sources + 1] = {
                type = source_type,
                tree = tree,
                namespace = namespace,
                load_all = load_all == true
            }
        end
    end

    local source_precedence = rawget(options, "source_precedence")
    if source_precedence == nil then
        source_precedence = { "local", "luarocks" }
    else
        validate_string_array(source_precedence, "Extension source precedence")
    end
    local source_precedence_set = {}
    for index = 1, rawlen(source_precedence) do
        local source_type = rawget(source_precedence, index)
        if source_type ~= "local" and source_type ~= "luarocks" then
            error("Unsupported extension source precedence: " .. source_type, 3)
        end
        if source_precedence_set[source_type] then
            error("Extension source precedence must not contain duplicates", 3)
        end
        source_precedence_set[source_type] = index
    end

    local enabled = rawget(options, "enabled")
    local enabled_set
    if enabled ~= nil then
        validate_string_array(enabled, "Enabled extension names")
        enabled_set = {}
        for index = 1, rawlen(enabled) do
            local name = rawget(enabled, index)
            if not valid_extension_name(name) then
                error("Enabled extension names must be valid identifiers", 3)
            end

            if enabled_set[name] then
                error("Enabled extension names must not contain duplicates: " .. name, 3)
            end
            enabled_set[name] = true
        end
    end

    local config = rawget(options, "config")
    if config ~= nil and type(config) ~= "table" then
        error("Extension configurations must be a table", 3)
    end
    config = config or {}
    for name, extension_config in next, config do
        if not valid_extension_name(name) then
            error("Extension configuration keys must be valid identifiers", 3)
        end
        if type(extension_config) ~= "table" then
            error("Extension configuration for " .. name .. " must be a table", 3)
        end
    end
    for _, source in ipairs(normalized_sources) do
        if source.type == "luarocks"
            and enabled_set == nil
            and not source.load_all then
            error(
                "LuaRocks extension sources require enabled names or load_all = true",
                3
            )
        end
    end

    return {
        sources = normalized_sources,
        enabled = enabled_set,
        config = config,
        source_precedence = source_precedence,
        source_precedence_set = source_precedence_set
    }
end

---@param options table
---@return table[]
function ExtensionManager:load_all(options)
    options = normalize_load_options(options)
    local results = {}
    local candidates_by_name = {}
    local names_seen = {}
    local ordered_candidates = {}
    local candidate_order = 0

    local function record_failure(name, source_type, manifest_path, message)
        local metadata = {
            name = name,
            source = source_type,
            manifest_path = manifest_path,
            state = "FAILED",
            error = tostring(message)
        }
        self.records[#self.records + 1] = metadata
        results[#results + 1] = metadata
        return metadata
    end

    for _, source_options in ipairs(options.sources) do
        local source
        local source_prefixes
        if source_options.type == "local" then
            source = LocalSource.new(
                source_options.path,
                source_options.allow_missing
            )
        else
            source = LuaRocksSource.new(
                source_options.tree,
                source_options.namespace
            )
            source_prefixes = source:configure()
        end
        for _, discovered in ipairs(source:discover()) do
            local manifest_ok, manifest = pcall(
                load_lua_file,
                discovered.manifest_path,
                "extension manifest",
                {}
            )
            local manifest_name = manifest_ok and type(manifest) == "table"
                and rawget(manifest, "name")
                or nil
            local entrypoint_ok, entrypoint, compatibility_info,
                functions_module
            if manifest_ok then
                entrypoint_ok, entrypoint, compatibility_info,
                    functions_module =
                    pcall(validate_manifest, manifest)
            else
                entrypoint_ok = false
                entrypoint = manifest
            end

            if not entrypoint_ok then
                record_failure(
                    manifest_name or discovered.manifest_path,
                    source_options.type,
                    discovered.manifest_path,
                    entrypoint
                )
            else
                local name = rawget(manifest, "name")
                names_seen[name] = true
                local selected = options.enabled ~= nil
                    and options.enabled[name] == true
                if options.enabled == nil then
                    selected = source_options.type == "local"
                        or source_options.load_all
                end
                if selected then
                    candidate_order = candidate_order + 1
                    local candidate = {
                        manifest = manifest,
                        validation = {
                            entrypoint = entrypoint,
                            compatibility_info = compatibility_info,
                            functions_module = functions_module
                        },
                        manifest_path = discovered.manifest_path,
                        module_name = discovered.module_name,
                        source = source_options.type,
                        source_prefixes = source_prefixes,
                        order = candidate_order,
                        requirements = rawget(manifest, "requires") or {}
                    }
                    local candidates = candidates_by_name[name]
                    if not candidates then
                        candidates = {}
                        candidates_by_name[name] = candidates
                    end
                    candidates[#candidates + 1] = candidate
                end
            end
        end
    end

    if options.enabled then
        for name in pairs(options.enabled) do
            if not names_seen[name] then
                error("Enabled extension was not discovered: " .. name, 2)
            end
        end
    end

    local selected_by_name = {}
    for name, candidates in pairs(candidates_by_name) do
        local winner = candidates[1]
        local winner_rank = options.source_precedence_set[winner.source] or math.huge
        local duplicate_source = false
        for index = 2, #candidates do
            local candidate = candidates[index]
            local candidate_rank =
                options.source_precedence_set[candidate.source] or math.huge
            if candidate.source == winner.source then
                duplicate_source = true
            elseif candidate_rank < winner_rank then
                winner = candidate
                winner_rank = candidate_rank
                duplicate_source = false
            elseif candidate_rank == winner_rank then
                duplicate_source = true
            end
        end
        if duplicate_source then
            record_failure(
                name,
                winner.source,
                winner.manifest_path,
                "Extension name is provided by multiple sources without precedence"
            )
        else
            selected_by_name[name] = winner
        end
    end

    local function parse_version(value)
        if type(value) ~= "string" then
            return nil
        end
        local parts = {}
        for part in value:gmatch("[^.]+") do
            if not part:match("^%d+$") then
                return nil
            end
            parts[#parts + 1] = tonumber(part)
        end
        if #parts < 1
            or #parts > 3
            or value:match("^%.")
            or value:match("%.$")
            or value:find("..", 1, true) then
            return nil
        end
        while #parts < 3 do
            parts[#parts + 1] = 0
        end
        return parts
    end

    local function compare_versions(left, right)
        for index = 1, 3 do
            if left[index] < right[index] then
                return -1
            elseif left[index] > right[index] then
                return 1
            end
        end
        return 0
    end

    local function parse_requirement(declaration)
        local name, constraint =
            declaration:match("^%s*([%w][%w%._%-]*)%s*(.-)%s*$")
        if not valid_extension_name(name) then
            error("Invalid extension dependency declaration: " .. declaration, 0)
        end
        if constraint == "" then
            return { name = name }
        end
        local operator = constraint:match("^([><=]+)")
        local version_text = operator and constraint:sub(#operator + 1):match("^%s*(.-)%s*$")
        local operators = {
            [">"] = true,
            [">="] = true,
            ["<"] = true,
            ["<="] = true,
            ["="] = true,
            ["=="] = true
        }
        local version = version_text and parse_version(version_text)
        if not operators[operator] or not version then
            error("Invalid extension dependency constraint: " .. declaration, 0)
        end
        return {
            name = name,
            operator = operator,
            version = version
        }
    end

    local function satisfies_version(actual_text, requirement)
        if not requirement.operator then
            return true
        end
        local actual = parse_version(actual_text)
        if not actual then
            return false
        end
        local comparison = compare_versions(actual, requirement.version)
        if requirement.operator == ">" then
            return comparison > 0
        elseif requirement.operator == ">=" then
            return comparison >= 0
        elseif requirement.operator == "<" then
            return comparison < 0
        elseif requirement.operator == "<=" then
            return comparison <= 0
        end
        return comparison == 0
    end

    local visit_state = {}
    local function resolve(name, chain)
        local candidate = selected_by_name[name]
        if not candidate then
            return false, "Required extension is not enabled or discovered: " .. name
        end
        if candidate.failure then
            visit_state[name] = "failed"
            return false, candidate.failure
        end
        if visit_state[name] == "visiting" then
            return false, "Extension dependency cycle: "
                .. table.concat(chain, " -> ")
                .. " -> "
                .. name
        end
        if visit_state[name] == "resolved" then
            return true
        end
        if visit_state[name] == "failed" then
            return false, candidate.failure
        end

        visit_state[name] = "visiting"
        chain[#chain + 1] = name
        for _, declaration in ipairs(candidate.requirements) do
            local requirement_ok, requirement = pcall(parse_requirement, declaration)
            if not requirement_ok then
                candidate.failure = requirement
                visit_state[name] = "failed"
                chain[#chain] = nil
                return false, requirement
            end
            local dependency = selected_by_name[requirement.name]
            if not dependency then
                candidate.failure =
                    "Required extension is not enabled or discovered: "
                    .. requirement.name
                visit_state[name] = "failed"
                chain[#chain] = nil
                return false, candidate.failure
            end
            if not satisfies_version(
                rawget(dependency.manifest, "version"),
                requirement
            ) then
                candidate.failure =
                    "Required extension version is incompatible: "
                    .. requirement.name
                visit_state[name] = "failed"
                chain[#chain] = nil
                return false, candidate.failure
            end
            local dependency_ok, dependency_error =
                resolve(requirement.name, chain)
            if not dependency_ok then
                candidate.failure =
                    "Required extension failed: "
                    .. requirement.name
                    .. " ("
                    .. tostring(dependency_error)
                    .. ")"
                visit_state[name] = "failed"
                chain[#chain] = nil
                return false, candidate.failure
            end
        end
        chain[#chain] = nil
        visit_state[name] = "resolved"
        ordered_candidates[#ordered_candidates + 1] = candidate
        return true
    end

    local resolution_order = {}
    for name in pairs(selected_by_name) do
        resolution_order[#resolution_order + 1] = name
    end
    table.sort(resolution_order, function(left, right)
        return selected_by_name[left].order < selected_by_name[right].order
    end)

    local capability_owners = {}
    for _, name in ipairs(resolution_order) do
        local candidate = selected_by_name[name]
        for capability, provided_names in pairs(
            rawget(candidate.manifest, "provides") or {}
        ) do
            for _, provided_name in ipairs(provided_names) do
                local key = capability .. "\0" .. provided_name
                local previous_owner = capability_owners[key]
                if previous_owner then
                    local failure =
                        "Capability is provided by multiple extensions: "
                        .. capability
                        .. "."
                        .. provided_name
                    candidate.failure = failure
                    selected_by_name[previous_owner].failure = failure
                else
                    capability_owners[key] = name
                end
            end
        end
    end

    for _, name in ipairs(resolution_order) do
        local resolved, failure = resolve(name, {})
        if not resolved then
            local candidate = selected_by_name[name]
            candidate.failure = candidate.failure or failure
        end
    end

    for name, candidate in pairs(selected_by_name) do
        if candidate.failure and visit_state[name] == "failed" then
            record_failure(
                name,
                candidate.source,
                candidate.manifest_path,
                candidate.failure
            )
        end
    end

    for _, candidate in ipairs(ordered_candidates) do
        local name = rawget(candidate.manifest, "name")
        local dependency_failed
        for _, declaration in ipairs(candidate.requirements) do
            local requirement_ok, requirement = pcall(parse_requirement, declaration)
            if requirement_ok then
                local dependency = self.extensions[requirement.name]
                if not dependency or dependency.metadata.state ~= "STARTED" then
                    dependency_failed = "Required extension did not start: "
                        .. requirement.name
                    break
                end
            else
                dependency_failed = requirement
                break
            end
        end
        if dependency_failed then
            record_failure(
                name,
                candidate.source,
                candidate.manifest_path,
                dependency_failed
            )
        else
            local loaded_ok, metadata = pcall(
                load_extension,
                self,
                candidate.manifest_path,
                options.config[name],
                candidate.manifest,
                candidate.validation,
                candidate.module_name,
                true,
                candidate.source_prefixes
            )
            if loaded_ok then
                metadata.source = candidate.source
                metadata.manifest_path = candidate.manifest_path
                results[#results + 1] = metadata
            else
                record_failure(
                    name,
                    candidate.source,
                    candidate.manifest_path,
                    metadata
                )
            end
        end
    end

    return setmetatable(results, { __aither_array = true })
end

-- The mode keeps declared functions on the typed SDK path: "declared"
-- requires a declaration, "undeclared" rejects one, and nil is the Lua
-- host and extension-to-extension path, where values stay native tables.
---@param name string
---@param method string
---@param arguments table?
---@param mode string?
---@return any
function ExtensionManager:invoke(name, method, arguments, mode)
    if not Validation.is_non_empty_string(name) then
        error("Extension name must be a non-empty string", 2)
    end
    if not Validation.is_non_empty_string(method) then
        error("Extension operation must be a non-empty string", 2)
    end
    if arguments ~= nil and type(arguments) ~= "table" then
        error("Extension arguments must be a table", 2)
    end

    local loaded = self.extensions[name]
    if not loaded then
        error("Extension is not loaded: " .. name, 2)
    end
    local operation = loaded.instance[method]
    if type(operation) ~= "function" then
        error("Extension operation is not available: " .. name .. "." .. method, 2)
    end

    local declaration = loaded.functions
        and loaded.functions[method]
    if mode == "declared" and not declaration then
        error(
            "Extension operation is not a declared function: "
                .. name .. "." .. method,
            2
        )
    end
    if mode == "undeclared" and declaration then
        error(
            "Extension operation " .. name .. "." .. method
                .. " is declared; call it through the typed"
                .. " extension interface",
            2
        )
    end
    if declaration then
        Functions.validate_arguments(
            name,
            method,
            declaration,
            arguments or {}
        )
    end

    local ok, result = pcall(function()
        return with_search_paths(
            loaded.package_path_prefix,
            loaded.package_cpath_prefix,
            function()
                return operation(arguments or {})
            end
        )
    end)
    if not ok then
        error(
            "Extension call failed for " .. name .. "." .. method .. ": " .. tostring(result),
            2
        )
    end
    if declaration then
        Functions.validate_result(name, method, declaration, result)
    end
    return result
end

function ExtensionManager:capabilities()
    local capabilities = {}
    for _, name in ipairs(self.order) do
        local loaded = self.extensions[name]
        if loaded and loaded.metadata.state == "STARTED" then
            local operations = {}
            for operation in pairs(loaded.instance) do
                operations[#operations + 1] = operation
            end
            table.sort(operations)
            setmetatable(operations, { __aither_array = true })

            for capability, provided_names in pairs(
                rawget(loaded.manifest, "provides") or {}
            ) do
                local capability_entries = capabilities[capability]
                if not capability_entries then
                    capability_entries = {}
                    capabilities[capability] = capability_entries
                end
                for _, provided_name in ipairs(provided_names) do
                    capability_entries[provided_name] = {
                        extension = name,
                        operations = operations
                    }
                end
            end
        end
    end
    return capabilities
end

function ExtensionManager:invoke_capability(
    capability,
    provided_name,
    operation,
    arguments,
    mode
)
    if not Validation.is_non_empty_string(capability)
        or not Validation.is_non_empty_string(provided_name) then
        error("Extension capability and name must be non-empty strings", 2)
    end
    local capabilities = self:capabilities()
    local entries = capabilities[capability]
    local entry = entries and entries[provided_name]
    if not entry then
        error(
            "Extension capability is not available: "
                .. capability
                .. "."
                .. provided_name,
            2
        )
    end
    return self:invoke(entry.extension, operation, arguments, mode)
end

---@return string?
function ExtensionManager:shutdown_all()
    local errors = {}
    for index = #self.order, 1, -1 do
        local name = self.order[index]
        local loaded = self.extensions[name]
        if loaded.definition.shutdown then
            local ok, err = pcall(function()
                return with_search_paths(
                    loaded.package_path_prefix,
                    loaded.package_cpath_prefix,
                    function()
                        return loaded.definition.shutdown(
                            loaded.instance,
                            self.runtime
                        )
                    end
                )
            end)
            if not ok then
                errors[#errors + 1] = name .. ": " .. tostring(err)
                loaded.metadata.error = tostring(err)
            end
        end
        loaded.metadata.state = "STOPPED"
    end

    self.extensions = {}
    self.order = {}
    if #errors > 0 then
        return "Extension shutdown failed: " .. table.concat(errors, "; ")
    end
end


-- Reads and validates an extension manifest and its typed function
-- declaration without loading or executing the extension: the
-- entrypoint is never evaluated, initialize/start never run, and
-- nothing is registered in any Runtime. The manifest and declaration
-- chunks are evaluated in an empty environment, exactly as the
-- loader evaluates them, so this is not static parsing and the files
-- remain trusted code.
--
-- The returned document is the normalized declaration contract every
-- SDK and build tool consumes: manifest identity and version fields,
-- the compatibility gate result, and the normalized functions table
-- (absent when the extension declares none). SDKs must not re-read
-- the Lua files themselves; a new SDK implements its typed surface
-- from this document alone.
---@param manifest_path string
---@return table document
function Extensions.read_declaration(manifest_path)
    if not Validation.is_non_empty_string(manifest_path) then
        error("Extension manifest path must be a non-empty string", 2)
    end
    local directory = extension_directory(manifest_path)
    local manifest = load_lua_file(manifest_path, "extension manifest", {})
    local _, compatibility_info, functions_module =
        validate_manifest(manifest)
    local name = rawget(manifest, "name")
    local functions_declaration
    if functions_module then
        local functions_path =
            functions_module:gsub("%.", "/") .. ".lua"
        local raw_declaration = load_lua_file(
            join_path(directory, functions_path),
            "extension function declaration",
            {}
        )
        functions_declaration =
            Functions.validate_declaration(raw_declaration, name)
    end
    return {
        name = name,
        version = rawget(manifest, "version"),
        aither_version = compatibility_info.aither_version,
        compatibility = compatibility_info.compatibility,
        deprecated = compatibility_info.deprecated,
        warning = compatibility_info.warning,
        functions = functions_declaration
    }
end

Extensions.COMPATIBILITY_VERSION = COMPATIBILITY_VERSION
---@param manifest table
---@return boolean valid
---@return string detail Validated entrypoint when valid, otherwise a validation error.
---@return table? compatibility_info Declared aither_version and compatibility,
---whether the extension is deprecated, and its deprecation warning when it is.
function Extensions.validate_manifest(manifest)
    local ok, entrypoint, compatibility_info, functions_module =
        pcall(validate_manifest, manifest)
    if ok then
        return true, entrypoint, compatibility_info, functions_module
    end
    return false, entrypoint
end

return Extensions
