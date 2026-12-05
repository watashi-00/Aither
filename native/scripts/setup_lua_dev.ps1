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
$archiveDirectory = Join-Path $env:TEMP "aither-lua-source"
$archivePath = Join-Path $archiveDirectory "lua-5.5.1.tar.gz"
$sourceDirectory = Join-Path $archiveDirectory "lua-5.5.1"

New-Item -ItemType Directory -Force -Path $archiveDirectory, $includeDirectory | Out-Null
curl.exe -L --fail --silent --show-error -o $archivePath "https://www.lua.org/ftp/lua-5.5.1.tar.gz"
if ($LASTEXITCODE -ne 0) {
    throw "Failed to download Lua 5.5.1 development headers"
}

$archiveHash = (Get-FileHash -Algorithm SHA256 $archivePath).Hash.ToLowerInvariant()
if ($archiveHash -ne "1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce") {
    throw "Lua source archive checksum did not match the published checksum"
}

if (Test-Path -LiteralPath $sourceDirectory) {
    Remove-Item -LiteralPath $sourceDirectory -Recurse -Force
}
tar.exe -xzf $archivePath -C $archiveDirectory
if ($LASTEXITCODE -ne 0) {
    throw "Failed to extract Lua 5.5.1 headers"
}

foreach ($header in @("lua.h", "luaconf.h", "lauxlib.h", "lualib.h")) {
    Copy-Item -LiteralPath (Join-Path $sourceDirectory "src\$header") `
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
