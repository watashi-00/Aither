param(
    # Full (default) is the local all-layers suite. Runtime proves only
    # the Lua and native C core, which is what CI runs on Windows; the
    # Java SDK layer is proven separately by its own CI matrix.
    [ValidateSet("Full", "Runtime")]
    [string]$Scope = "Full"
)

$ErrorActionPreference = "Stop"

function Invoke-External {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,
        [string[]]$Arguments = @()
    )

    # Capture output so a failure can be surfaced as a workflow
    # annotation; the step log alone is not always reachable.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $Executable @Arguments 2>&1
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    $output | ForEach-Object { Write-Host $_ }
    if ($LASTEXITCODE -ne 0) {
        $tail = ($output | Select-Object -Last 30) -join "`n"
        if ($tail.Length -gt 3000) {
            $tail = $tail.Substring($tail.Length - 3000)
        }
        $escaped = $tail.Replace("%", "%25").Replace("`r", "").Replace("`n", "%0A")
        Write-Host "::error::$Executable $($Arguments -join ' ') failed: $escaped"
        throw "$Executable exited with code $LASTEXITCODE"
    }
}

function Import-VisualStudioEnvironment {
    $compiler = Get-Command cl.exe -ErrorAction SilentlyContinue
    if ($env:VSCMD_ARG_TGT_ARCH -eq "x64" -and $compiler) {
        return
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -LiteralPath $vswhere)) {
        throw "Visual Studio C++ Build Tools are required. Install the x64 C++ tools workload."
    }

    $installation = & $vswhere -latest -products "*" `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $installation) {
        throw "Could not locate Visual Studio C++ Build Tools. Install the x64 C++ tools workload."
    }

    $developerCommand = Join-Path $installation "Common7\Tools\VsDevCmd.bat"
    if (-not (Test-Path -LiteralPath $developerCommand)) {
        throw "Visual Studio developer command was not found: $developerCommand"
    }

    $environmentLines = & $env:ComSpec /d /s /c `
        "call `"$developerCommand`" -arch=x64 -host_arch=x64 >nul && set"
    if ($LASTEXITCODE -ne 0) {
        throw "Could not initialize the Visual Studio x64 build environment."
    }
    foreach ($line in $environmentLines) {
        $separator = $line.IndexOf("=")
        if ($separator -gt 0) {
            $name = $line.Substring(0, $separator)
            [Environment]::SetEnvironmentVariable(
                $name,
                $line.Substring($separator + 1),
                "Process"
            )
        }
    }
    if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
        throw "Visual Studio environment did not provide cl.exe."
    }
}

$vcpkgRevision = "0e54c56a29db185d784a3afeb864b8ca822c1866"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$pythonEnvironment = $null
Push-Location $repoRoot

try {
    $cmake = Get-Command cmake.exe -ErrorAction Stop
    $null = Get-Command ninja.exe -ErrorAction Stop
    $ctest = Get-Command ctest.exe -ErrorAction Stop
    # javac is always required: the native build produces the JNI
    # library and needs JDK headers in both scopes. Running Java and
    # Maven belongs to the Full scope only.
    $javac = Get-Command javac.exe -ErrorAction Stop
    $java = $null
    $maven = $null
    if ($Scope -eq "Full") {
        $java = Get-Command java.exe -ErrorAction Stop
        $maven = Get-Command mvn.cmd -ErrorAction Stop
    }
    $python = Get-Command python.exe -ErrorAction Stop
    $git = Get-Command git.exe -ErrorAction Stop

    if (-not $env:JAVA_HOME) {
        $env:JAVA_HOME = Split-Path (Split-Path $javac.Source -Parent) -Parent
    }

    Import-VisualStudioEnvironment

    $luaDependencyRoot = Join-Path $repoRoot "native\.deps\lua-5.5.1"
    $luaInclude = Join-Path $luaDependencyRoot "include"
    $luaImportLibrary = Join-Path $luaDependencyRoot "lua55.lib"
    $luaRuntime = Join-Path $luaDependencyRoot "lua55.dll"
    $luaExecutable = Join-Path $luaDependencyRoot "lua.exe"
    $hasLuaRuntime = (Test-Path -LiteralPath (Join-Path $luaInclude "lua.h")) -and
        (Test-Path -LiteralPath $luaImportLibrary) -and
        (Test-Path -LiteralPath $luaRuntime) -and
        (Test-Path -LiteralPath $luaExecutable)
    if (-not $hasLuaRuntime) {
        Write-Host "Building Lua 5.5.1 Windows runtime from the project fork..."
        & (Join-Path $repoRoot "native\scripts\setup_lua_dev.ps1")
        if ($LASTEXITCODE -ne 0) {
            throw "Lua development setup failed with code $LASTEXITCODE"
        }
    }
    $lua = Get-Item -LiteralPath $luaExecutable

    $vcpkgRoot = Join-Path $repoRoot "native\.deps\vcpkg"
    $vcpkgExecutable = Join-Path $vcpkgRoot "vcpkg.exe"
    $opensslExecutable = Join-Path `
        $vcpkgRoot `
        "installed\x64-windows\tools\openssl\openssl.exe"
    # CI restores a prepared dependency tree from cache (pinned vcpkg
    # revision plus installed OpenSSL) without the .git directory.
    $hasPreparedVcpkg = (Test-Path -LiteralPath $vcpkgExecutable) -and
        (Test-Path -LiteralPath $opensslExecutable)
    if (-not $hasPreparedVcpkg) {
        if (-not (Test-Path -LiteralPath (Join-Path $vcpkgRoot ".git"))) {
            if (Test-Path -LiteralPath $vcpkgRoot) {
                throw "The vcpkg cache exists but is not a Git checkout: $vcpkgRoot"
            }
            Write-Host "Cloning the pinned vcpkg checkout..."
            Invoke-External $git.Source @(
                "clone", "--filter=blob:none", "--no-checkout",
                "https://github.com/microsoft/vcpkg.git",
                $vcpkgRoot
            )
            Invoke-External $git.Source @(
                "-C", $vcpkgRoot, "fetch", "--depth", "1",
                "origin", $vcpkgRevision
            )
        }
        Invoke-External $git.Source @(
            "-C", $vcpkgRoot, "checkout", $vcpkgRevision
        )
        if (-not (Test-Path -LiteralPath $vcpkgExecutable)) {
            Write-Host "Bootstrapping vcpkg..."
            Invoke-External (Join-Path $vcpkgRoot "bootstrap-vcpkg.bat") @("-disableMetrics")
        }
        Write-Host "Preparing pinned OpenSSL development files..."
        Invoke-External $vcpkgExecutable @(
            "install", "openssl[tools]:x64-windows"
        )
    }
    $env:VCPKG_ROOT = $vcpkgRoot
    $opensslBin = Join-Path $vcpkgRoot "installed\x64-windows\bin"
    $opensslTools = Join-Path $vcpkgRoot "installed\x64-windows\tools\openssl"
    $env:PATH = "$opensslBin;$env:PATH"
    $env:PATH = "$opensslTools;$env:PATH"
    $env:OPENSSL_BIN_DIR = $opensslTools
    $env:OPENSSL_EXECUTABLE = Join-Path `
        $vcpkgRoot `
        "installed\x64-windows\tools\openssl\openssl.exe"
    if (-not (Test-Path -LiteralPath $env:OPENSSL_EXECUTABLE)) {
        throw "vcpkg did not install the OpenSSL test executable: $($env:OPENSSL_EXECUTABLE)"
    }

    $nativeBuild = Join-Path $repoRoot "build\native"
    $benchmarkBuild = Join-Path $repoRoot "build\embedding-benchmark"
    $javaTarget = Join-Path $repoRoot "sdks\aither-java\runtime\target"
    # The Node-API addon (npm run build:native) shares build/native but is
    # not rebuilt by this script; preserve it across the clean so switching
    # between Java/core and JavaScript SDK work does not break the addon.
    $nodeAddon = Join-Path $nativeBuild "aither_napi.node"
    $preservedAddon = $null
    if (Test-Path -LiteralPath $nodeAddon) {
        $preservedAddon = Join-Path $env:TEMP (
            "aither-napi-" + [guid]::NewGuid().ToString("N") + ".node"
        )
        Copy-Item -LiteralPath $nodeAddon -Destination $preservedAddon
    }
    foreach ($generatedBuild in @($nativeBuild, $benchmarkBuild, $javaTarget)) {
        if (Test-Path -LiteralPath $generatedBuild) {
            Remove-Item -LiteralPath $generatedBuild -Recurse -Force
        }
    }

    Write-Host "Configuring and building native runtime and Java/JNI libraries..."
    Invoke-External $cmake.Source @(
        "-S", "native",
        "-B", "build/native",
        "-G", "Ninja",
        "-DCMAKE_C_COMPILER=cl",
        "-DCMAKE_TOOLCHAIN_FILE=$vcpkgRoot/scripts/buildsystems/vcpkg.cmake",
        "-DVCPKG_TARGET_TRIPLET=x64-windows",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DAITHER_BUILD_JAVA_SDK=ON",
        "-DLUA_INCLUDE_DIR:PATH=$luaInclude",
        "-DLUA_LIBRARY:FILEPATH=$luaImportLibrary",
        "-DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH=$luaRuntime"
    )
    Invoke-External $cmake.Source @("--build", "build/native", "--parallel")

    if ($preservedAddon) {
        Copy-Item -LiteralPath $preservedAddon -Destination $nodeAddon
        Remove-Item -LiteralPath $preservedAddon -Force
        $preservedAddon = $null
        Write-Host "Preserved the existing Node-API addon: $nodeAddon"
    }

    $requiredNativeFiles = @(
        "aither_java.dll",
        "aither_shim.dll",
        "aither_shim.lib",
        "lua55.dll",
        "lua\aither\transport\_native.dll",
        "lua\aither\fs\_native.dll"
    )
    foreach ($relativePath in $requiredNativeFiles) {
        $artifact = Join-Path $nativeBuild $relativePath
        if (-not (Test-Path -LiteralPath $artifact)) {
            throw "Native build did not produce required artifact: $artifact"
        }
    }

    $env:PATH = "$nativeBuild;$luaDependencyRoot;$env:PATH"
    $env:LUA_PATH = "$(Join-Path $repoRoot 'src\?.lua');$(Join-Path $repoRoot 'src\?\init.lua');$(Join-Path $repoRoot 'tests\?.lua');$(Join-Path $repoRoot 'tests\?\init.lua');;"
    $env:LUA_CPATH = "$(Join-Path $nativeBuild 'lua\?.dll');;"

    $ctestListing = & $ctest.Source --test-dir $nativeBuild -N
    if ($LASTEXITCODE -ne 0) {
        throw "CTest discovery failed with code $LASTEXITCODE"
    }
    $ctestListing | ForEach-Object { Write-Host $_ }
    if (($ctestListing -join "`n") -match "Total Tests:\s*0") {
        Write-Host "No native CTest tests are registered in the current CMake sources."
    } else {
        Invoke-External $ctest.Source @("--test-dir", $nativeBuild, "--output-on-failure")
    }

    $luaTestDirectory = Join-Path $repoRoot "tests\runtime\lua"
    $luaTests = Get-ChildItem -LiteralPath $luaTestDirectory -Filter "*_test.lua" -File -Recurse |
        Sort-Object FullName
    if (-not $luaTests) {
        throw "No Lua test files found in $luaTestDirectory"
    }
    foreach ($test in $luaTests) {
        Write-Host "Running $($test.Name)..."
        Invoke-External $lua.FullName @($test.FullName)
    }

    Write-Host "Running native worker-pool integration tests against a local fake provider..."
    $env:PYTHONDONTWRITEBYTECODE = "1"
    Invoke-External $python.Source @(
        "-m", "unittest", "tests.integration.python.worker_pool_integration_test"
    )
    Write-Host "Running standalone service process integration test..."
    Invoke-External $python.Source @(
        "-m", "unittest", "tests.integration.python.service_process_test"
    )
    Write-Host "Running native TLS integration test..."
    Invoke-External $python.Source @(
        "-m", "unittest", "tests.integration.python.native_tls_integration_test"
    )

    if ($Scope -eq "Full") {
        Write-Host "Building benchmark host executables..."
        Invoke-External $cmake.Source @(
            "-S", "benchmarks",
            "-B", "build/embedding-benchmark",
            "-G", "Ninja",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DAITHER_NATIVE_DIR=$nativeBuild"
        )
        Invoke-External $cmake.Source @(
            "--build", "build/embedding-benchmark", "--parallel"
        )

        Write-Host "Packaging Java SDK and running JNI smoke test..."
        Invoke-External $maven.Source @(
            "-B", "-f", "sdks/aither-java/build/pom.xml", "clean", "install"
        )
        Write-Host "Testing the Java consumer quickstart..."
        # The quickstart pom pins the published release; override it so
        # this proves the packaged SDK from this tree.
        $treeVersion = (Get-Content VERSION -Raw).Trim()
        Invoke-External $maven.Source @(
            "-B", "-f", "examples/quickstart/java/pom.xml",
            "-Daither.version=$treeVersion", "test"
        )
        $javaClasspath = "sdks\aither-java\runtime\target\classes;sdks\aither-java\runtime\target\test-classes"
        Invoke-External $java.Source @(
            "--enable-native-access=ALL-UNNAMED",
            "-cp", $javaClasspath, "io.aither.sdk.runtime.JniBoundarySmokeTest"
        )
        $serviceClientTarget = "sdks\aither-java\service-client\target"
        $dependencyClasspathFile = Join-Path $serviceClientTarget "test-classpath.txt"
        Invoke-External $maven.Source @(
            "-B", "-f", "sdks/aither-java/service-client/pom.xml", "dependency:build-classpath",
            "-Dmdep.includeScope=test",
            "-Dmdep.outputFile=target/test-classpath.txt"
        )
        $dependencyClasspath = Get-Content -LiteralPath $dependencyClasspathFile -Raw
        $javaClasspathWithDependencies = "$serviceClientTarget\classes;$serviceClientTarget\test-classes;$javaClasspath;$dependencyClasspath"
        Invoke-External $java.Source @(
            "--enable-native-access=ALL-UNNAMED",
            "-cp", $javaClasspathWithDependencies, "io.aither.sdk.client.AitherClientSmokeTest"
        )

        $pythonEnvironment = Join-Path $env:TEMP (
            "aither-test-python-" + [guid]::NewGuid().ToString("N")
        )
        Write-Host "Installing isolated Python dependencies for benchmark integration tests..."
        Invoke-External $python.Source @("-m", "venv", $pythonEnvironment)
        $testPython = Join-Path $pythonEnvironment "Scripts\python.exe"
        Invoke-External $testPython @(
            "-m", "pip", "install", "--disable-pip-version-check",
            "-r", "benchmarks\langchain\requirements.txt"
        )
        $env:PYTHONDONTWRITEBYTECODE = "1"
        Write-Host "Running GPU-free benchmark integration tests..."
        foreach ($subdir in @("aither")) {
            $testDir = Join-Path "benchmarks" $subdir
            if (Test-Path -LiteralPath $testDir) {
                Invoke-External $testPython @(
                    "-m", "unittest", "discover", "-s", $testDir, "-p", "test_*.py"
                )
            }
        }
    }

    Write-Host "All configured test and build steps passed."
} finally {
    # If the native build failed before the restore above, still put the
    # preserved Node-API addon back so a failed run does not delete it.
    if ($preservedAddon -and (Test-Path -LiteralPath $preservedAddon)) {
        $addonDirectory = Split-Path -Parent $nodeAddon
        if (-not (Test-Path -LiteralPath $addonDirectory)) {
            New-Item -ItemType Directory -Path $addonDirectory -Force | Out-Null
        }
        Copy-Item -LiteralPath $preservedAddon -Destination $nodeAddon
        Remove-Item -LiteralPath $preservedAddon -Force
        Write-Host "Restored the preserved Node-API addon: $nodeAddon"
    }
    if ($pythonEnvironment -and (Test-Path -LiteralPath $pythonEnvironment)) {
        Remove-Item -LiteralPath $pythonEnvironment -Recurse -Force
    }
    Pop-Location
}
