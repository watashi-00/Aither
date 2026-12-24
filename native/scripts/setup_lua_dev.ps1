$ErrorActionPreference = "Stop"

# Build lua55.dll and lua.exe from the project fork with MSVC x64.
# The pinned commit is the exact upstream v5.5.1 commit; the fork
# carries no language changes yet. It exists so measured, optional
# optimizations can land there later without making them a requirement
# to run Aither. The same commit exists upstream, so
# AITHER_LUA_SOURCE_URL=https://github.com/lua/lua.git builds from the
# official repository with identical sources. The official release
# tarball is https://www.lua.org/ftp/lua-5.5.1.tar.gz with SHA-256
# 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce.
$luaCommit = "7579fc9d7ed90240487251dfb69168f8e64e9294"
$luaSourceUrl = if ($env:AITHER_LUA_SOURCE_URL) {
    $env:AITHER_LUA_SOURCE_URL
} else {
    "https://github.com/watashi-00/umbra.git"
}

$compiler = Get-Command cl.exe -ErrorAction SilentlyContinue
$linker = Get-Command link.exe -ErrorAction SilentlyContinue
$dumpbin = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
if (-not $compiler -or -not $linker -or -not $dumpbin) {
    throw "MSVC x64 tools (cl.exe, link.exe, dumpbin.exe) are required. Run from a Visual Studio Developer PowerShell with the x64 C++ tools."
}
if ($env:VSCMD_ARG_TGT_ARCH -and $env:VSCMD_ARG_TGT_ARCH -ne "x64") {
    throw "MSVC target architecture must be x64, got $($env:VSCMD_ARG_TGT_ARCH)."
}

$dependencyRoot = Join-Path $PSScriptRoot "..\.deps\lua-5.5.1"
$includeDirectory = Join-Path $dependencyRoot "include"
$buildRoot = Join-Path $env:TEMP ("aither-lua-5.5.1-" + [guid]::NewGuid().ToString("N"))
$sourceDirectory = Join-Path $buildRoot "lua"
$objectDirectory = Join-Path $buildRoot "objects"

try {
    New-Item -ItemType Directory -Force -Path `
        $sourceDirectory, $objectDirectory, $includeDirectory | Out-Null

    git init --quiet $sourceDirectory
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to initialize the Lua source checkout"
    }
    git -C $sourceDirectory remote add origin $luaSourceUrl
    git -C $sourceDirectory fetch --quiet --depth 1 origin $luaCommit
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to fetch Lua 5.5.1 sources"
    }
    git -C $sourceDirectory checkout --quiet FETCH_HEAD
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to check out Lua 5.5.1 sources"
    }
    $fetchedCommit = (git -C $sourceDirectory rev-parse HEAD).Trim()
    if ($fetchedCommit -ne $luaCommit) {
        throw "Lua source commit mismatch: expected $luaCommit, got $fetchedCommit"
    }

    # Same object list the Linux and macOS scripts compile, matching
    # the official release archive. ltests.o is development-only and
    # stays out. LUA_BUILD_AS_DLL makes the library objects export the
    # public API and lua.c import it, so the import library comes from
    # the link itself.
    $luaObjects = @(
        "lapi", "lcode", "lctype", "ldebug", "ldo", "ldump", "lfunc",
        "lgc", "llex", "lmem", "lobject", "lopcodes", "lparser",
        "lstate", "lstring", "ltable", "ltm", "lundump", "lvm", "lzio",
        "lauxlib", "lbaselib", "lcorolib", "ldblib", "liolib",
        "lmathlib", "loadlib", "loslib", "lstrlib", "ltablib",
        "lutf8lib", "linit"
    )
    $compileFlags = @(
        "/nologo", "/TC", "/std:c11", "/O2", "/W3", "/MD",
        "/DLUA_BUILD_AS_DLL", "/D_CRT_SECURE_NO_WARNINGS"
    )
    foreach ($object in $luaObjects + "lua") {
        $source = Join-Path $sourceDirectory "$object.c"
        $output = Join-Path $objectDirectory "$object.obj"
        & $compiler.Source @compileFlags /c $source "/Fo$output"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to compile $object.c"
        }
    }

    $libraryObjects = $luaObjects | ForEach-Object {
        Join-Path $objectDirectory "$_.obj"
    }
    $dllPath = Join-Path $dependencyRoot "lua55.dll"
    $importLibraryPath = Join-Path $dependencyRoot "lua55.lib"
    & $linker.Source /nologo /DLL "/OUT:$dllPath" `
        "/IMPLIB:$importLibraryPath" @libraryObjects
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to link lua55.dll"
    }

    $executablePath = Join-Path $dependencyRoot "lua.exe"
    & $linker.Source /nologo "/OUT:$executablePath" `
        (Join-Path $objectDirectory "lua.obj") $importLibraryPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to link lua.exe"
    }

    foreach ($header in @("lua.h", "luaconf.h", "lauxlib.h", "lualib.h")) {
        Copy-Item -LiteralPath (Join-Path $sourceDirectory $header) `
            -Destination (Join-Path $includeDirectory $header) -Force
    }

    $exports = & $dumpbin.Source /nologo /exports $dllPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to read lua55.dll exports"
    }
    $exportNames = $exports | ForEach-Object {
        if ($_ -match "^\s+\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(\S+)\s*$") {
            $Matches[1]
        }
    }
    if ($exportNames.Count -lt 100) {
        throw "lua55.dll exports only $($exportNames.Count) symbols"
    }

    $dependents = & $dumpbin.Source /nologo /dependents $dllPath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to read lua55.dll dependents"
    }
    Write-Output "lua55.dll exports $($exportNames.Count) symbols"
    $dependents | ForEach-Object { Write-Output $_ }

    & $executablePath -e "assert(_VERSION == 'Lua 5.5')"
    if ($LASTEXITCODE -ne 0) {
        throw "Built lua.exe failed its version check"
    }

    Write-Output "Lua 5.5.1 Windows runtime is ready in $dependencyRoot"
} finally {
    if (Test-Path -LiteralPath $buildRoot) {
        Remove-Item -LiteralPath $buildRoot -Recurse -Force
    }
}
