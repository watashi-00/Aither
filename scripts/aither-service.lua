local script_path = arg[0] or ""
local repository_root = script_path:match("^(.*)[/\\]scripts[/\\][^/\\]+$")
if repository_root == nil or repository_root == "" then
    repository_root = "."
end

package.path = repository_root .. "/src/?.lua;"
    .. repository_root .. "/src/?/init.lua;"
    .. package.path

local native_extension = package.config:sub(1, 1) == "\\" and "dll" or "so"
package.cpath = repository_root .. "/build/native/lua/?."
    .. native_extension .. ";"
    .. package.cpath

local ok, failure = xpcall(function()
    require("aither.service.main").run()
end, debug.traceback)
if not ok then
    io.stderr:write("Aither service failed: ", tostring(failure), "\n")
    os.exit(1)
end
