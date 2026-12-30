local Aither = require("aither")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
    return err
end

local host_package_path = package.path
local host_package_cpath = package.cpath

-- A failing initialize leaves no partial registration behind: every
-- surface the extension registered from is rolled back, the
-- extension is not registered, package.path is unchanged, and a
-- retry fails with the original cause instead of a duplicate
-- registration error.
local failing_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
assert_error(function()
    failing_runtime:load_extension(
        "tests/fixtures/extensions-rollback/failing/manifest.lua")
end, "boom in initialize")
assert(not failing_runtime.provider_registries.chat:has("rollback.chat"))
assert(not failing_runtime.tool_registry:has("rollback_tool"))
assert(not failing_runtime.token_counter_registry:has("rollback_counter"))
assert(#failing_runtime.hooks.before_provider == 0)
assert(#failing_runtime.events.callbacks == 0)
assert(failing_runtime.extensions.extensions["example.rollback-failing"] == nil)
assert(package.path == host_package_path)
assert(package.cpath == host_package_cpath)
assert_error(function()
    failing_runtime:load_extension(
        "tests/fixtures/extensions-rollback/failing/manifest.lua")
end, "boom in initialize")

-- An instance that fails validation after initialize (a declared
-- function it does not provide) is shut down and rolled back.
_G.__rollback_missing_shutdown = nil
local missing_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
assert_error(function()
    missing_runtime:load_extension(
        "tests/fixtures/extensions-rollback/missing-function/manifest.lua")
end, "declares function declared but does not provide it")
assert(_G.__rollback_missing_shutdown == true)
assert(#missing_runtime.hooks.before_provider == 0)
assert(missing_runtime.extensions.extensions["example.rollback-missing"] == nil)
assert(package.path == host_package_path)

-- A failing start shuts the instance down and rolls back.
_G.__rollback_start_shutdown = nil
local start_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
assert_error(function()
    start_runtime:load_extension(
        "tests/fixtures/extensions-rollback/start-failure/manifest.lua")
end, "boom in start")
assert(_G.__rollback_start_shutdown == true)
assert(#start_runtime.hooks.before_provider == 0)
assert(package.path == host_package_path)

-- A successful load does not leave the extension directory on
-- package.path, but the extension can still require its internal
-- modules while its code runs: in an operation, in the provider
-- factory resolved at Runtime start, and in shutdown.
_G.__rollback_lazy_shutdown = nil
local lazy_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1,
    chat_provider = "rollback.lazy-chat",
    chat = { model = "lazy-model" }
})
lazy_runtime:load_extension(
    "tests/fixtures/extensions-rollback/lazy/manifest.lua")
assert(package.path == host_package_path)
assert(package.cpath == host_package_cpath)
lazy_runtime:start()
assert(package.path == host_package_path)
local lazy_result = lazy_runtime:invoke_extension(
    "example.rollback-lazy",
    "lazy",
    {}
)
assert(lazy_result.value == "helper")
assert(package.path == host_package_path)
lazy_runtime:stop()
assert(_G.__rollback_lazy_shutdown == "helper")
assert(package.path == host_package_path)

-- Discovery loading also leaves the host search paths unchanged,
-- including the LuaRocks tree paths.
local discovered_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
local discovered = discovered_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions" },
        {
            type = "luarocks",
            tree = "tests/fixtures/luarocks-tree",
            load_all = true
        }
    }
})
assert(#discovered == 3)
assert(package.path == host_package_path)
assert(package.cpath == host_package_cpath)
discovered_runtime:start()
local rock_result = discovered_runtime:invoke_extension(
    "example.rock-echo",
    "echo",
    { message = "rock" }
)
assert(rock_result.message ~= nil)
assert(package.path == host_package_path)
discovered_runtime:stop()
assert(package.path == host_package_path)
assert(package.cpath == host_package_cpath)
