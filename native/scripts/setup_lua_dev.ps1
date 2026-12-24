$ErrorActionPreference = "Stop"

$luaCommand = Get-Command lua.exe -ErrorAction Stop
$luaDll = Join-Path (Split-Path $luaCommand.Source) "lua55.dll"
if (-not (Test-Path -LiteralPath $luaDll)) {
    throw "Could not find lua55.dll next to $($luaCommand.Source)"
}

$llvmReadObj = Get-Command llvm-readobj.exe -ErrorAction Stop
$llvmDllTool = Get-Command llvm-dlltool.exe -ErrorAction Stop
$dependencyRoot = Join-Path $PSScriptRoot "..\.deps\lua-5.5.1"
$includeDirectory = Join-Path $dependencyRoot "include"
$sourceRoot = Join-Path $env:TEMP "aither-lua-source"
$sourceDirectory = Join-Path $sourceRoot "lua"

# Lua headers come from the project fork, pinned to the exact upstream
# v5.5.1 commit. The fork carries no language changes yet; it exists so
# measured, optional optimizations can land there later without making
# them a requirement to run Aither. The same commit exists upstream, so
# AITHER_LUA_SOURCE_URL=https://github.com/lua/lua.git fetches from the
# official repository with identical sources. The official release
# tarball is https://www.lua.org/ftp/lua-5.5.1.tar.gz with SHA-256
# 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce.
$luaCommit = "7579fc9d7ed90240487251dfb69168f8e64e9294"
$luaSourceUrl = if ($env:AITHER_LUA_SOURCE_URL) {
    $env:AITHER_LUA_SOURCE_URL
} else {
    "https://github.com/watashi-00/lua.git"
}

New-Item -ItemType Directory -Force -Path $sourceRoot, $includeDirectory | Out-Null
if (Test-Path -LiteralPath $sourceDirectory) {
    Remove-Item -LiteralPath $sourceDirectory -Recurse -Force
}
git init --quiet $sourceDirectory
if ($LASTEXITCODE -ne 0) {
    throw "Failed to initialize the Lua source checkout"
}
git -C $sourceDirectory remote add origin $luaSourceUrl
git -C $sourceDirectory fetch --quiet --depth 1 origin $luaCommit
if ($LASTEXITCODE -ne 0) {
    throw "Failed to fetch Lua 5.5.1 development headers"
}
git -C $sourceDirectory checkout --quiet FETCH_HEAD
if ($LASTEXITCODE -ne 0) {
    throw "Failed to check out Lua 5.5.1 development headers"
}
$fetchedCommit = (git -C $sourceDirectory rev-parse HEAD).Trim()
if ($fetchedCommit -ne $luaCommit) {
    throw "Lua source commit mismatch: expected $luaCommit, got $fetchedCommit"
}

foreach ($header in @("lua.h", "luaconf.h", "lauxlib.h", "lualib.h")) {
    Copy-Item -LiteralPath (Join-Path $sourceDirectory $header) `
        -Destination (Join-Path $includeDirectory $header) -Force
}

$exports = & $llvmReadObj.Source --coff-exports $luaDll | ForEach-Object {
    if ($_ -match "^\s*Name: (.+)$") {
        $Matches[1]
    }
}
if ($exports.Count -lt 100) {
    throw "Could not read the Lua DLL export table"
}

$definitionPath = Join-Path $dependencyRoot "lua55.def"
$importLibraryPath = Join-Path $dependencyRoot "lua55.lib"
@("LIBRARY lua55.dll", "EXPORTS") + $exports |
    Set-Content -Encoding Ascii -LiteralPath $definitionPath

& $llvmDllTool.Source -m i386:x86-64 -D lua55.dll `
    -d $definitionPath -l $importLibraryPath
if ($LASTEXITCODE -ne 0) {
    throw "Failed to generate the Lua import library"
}

Write-Output "Lua 5.5.1 development files are ready in $dependencyRoot"
