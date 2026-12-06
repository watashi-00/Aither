$ErrorActionPreference = "Stop"

function Invoke-External {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,
        [string[]]$Arguments = @()
    )

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable exited with code $LASTEXITCODE"
    }
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$pythonEnvironment = $null
Push-Location $repoRoot

try {
    $cmake = Get-Command cmake.exe -ErrorAction Stop
    $null = Get-Command ninja.exe -ErrorAction Stop
    $ctest = Get-Command ctest.exe -ErrorAction Stop
    $java = Get-Command java.exe -ErrorAction Stop
    $javac = Get-Command javac.exe -ErrorAction Stop
    $maven = Get-Command mvn.cmd -ErrorAction Stop
    $lua = Get-Command lua.exe -ErrorAction Stop
    $python = Get-Command python.exe -ErrorAction Stop

    if (-not $env:JAVA_HOME) {
        $env:JAVA_HOME = Split-Path (Split-Path $javac.Source -Parent) -Parent
    }

    $luaDirectory = Split-Path $lua.Source -Parent
    $luaRuntime = Join-Path $luaDirectory "lua55.dll"
    if (-not (Test-Path -LiteralPath $luaRuntime)) {
        throw "Could not find lua55.dll next to $($lua.Source)"
    }

    $luaDependencyRoot = Join-Path $repoRoot "native\.deps\lua-5.5.1"
    $luaInclude = Join-Path $luaDependencyRoot "include"
    $luaImportLibrary = Join-Path $luaDependencyRoot "lua55.lib"
    $hasLuaHeaders = Test-Path -LiteralPath (Join-Path $luaInclude "lua.h")
    $hasLuaImportLibrary = Test-Path -LiteralPath $luaImportLibrary
    if (-not $hasLuaHeaders -or -not $hasLuaImportLibrary) {
        Write-Host "Preparing Lua 5.5.1 development files..."
        & (Join-Path $repoRoot "native\scripts\setup_lua_dev.ps1")
        if ($LASTEXITCODE -ne 0) {
            throw "Lua development setup failed with code $LASTEXITCODE"
        }
    }

    $nativeBuild = Join-Path $repoRoot "build\native"
    $benchmarkBuild = Join-Path $repoRoot "build\embedding-benchmark"
    $javaTarget = Join-Path $repoRoot "sdks\java\target"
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
        "-DCMAKE_BUILD_TYPE=Release",
        "-DAITHER_BUILD_JAVA_SDK=ON",
        "-DLUA_INCLUDE_DIR:PATH=$luaInclude",
        "-DLUA_LIBRARY:FILEPATH=$luaImportLibrary",
        "-DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH=$luaRuntime"
    )
    Invoke-External $cmake.Source @("--build", "build/native", "--parallel")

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

    $env:PATH = "$nativeBuild;$luaDirectory;$env:PATH"
    $env:LUA_PATH = "$(Join-Path $repoRoot 'src\?.lua');$(Join-Path $repoRoot 'src\?\init.lua');;"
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

    $luaTestDirectory = Join-Path $repoRoot "src\tests"
    # This test is launched by the Python worker-pool integration harness.
    $luaTests = Get-ChildItem -LiteralPath $luaTestDirectory -Filter "*_test.lua" -File |
        Where-Object { $_.Name -ne "worker_pool_integration_test.lua" } |
        Sort-Object Name
    if (-not $luaTests) {
        throw "No Lua test files found in $luaTestDirectory"
    }
    foreach ($test in $luaTests) {
        Write-Host "Running $($test.Name)..."
        Invoke-External $lua.Source @($test.FullName)
    }

    Write-Host "Running native worker-pool integration tests against a local fake provider..."
    $env:PYTHONDONTWRITEBYTECODE = "1"
    Invoke-External $python.Source @(
        "-m", "unittest", "src.tests.worker_pool_integration_test"
    )
    Write-Host "Running standalone service process integration test..."
    Invoke-External $python.Source @(
        "-m", "unittest", "src.tests.service_process_test"
    )
    Write-Host "Running native TLS integration test..."
    Invoke-External $python.Source @(
        "-m", "unittest", "src.tests.native_tls_integration_test"
    )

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
        "-B", "-f", "sdks/java/reactor/pom.xml", "clean", "install"
    )
    $exampleClasses = Join-Path $javaTarget "example-classes"
    New-Item -ItemType Directory -Force -Path $exampleClasses | Out-Null
    Invoke-External $javac.Source @(
        "-cp", (Join-Path $javaTarget "classes"),
        "-d", $exampleClasses,
        "sdks\java\examples\io\aither\sdk\examples\ChatExample.java",
        "sdks\java\examples\io\aither\sdk\examples\EmbeddingExample.java",
        "sdks\java\examples\io\aither\sdk\examples\AitheronExample.java",
        "sdks\java\examples\io\aither\sdk\examples\RetrievalExample.java"
    )
    $javaClasspath = "sdks\java\target\classes;sdks\java\target\test-classes"
    Invoke-External $java.Source @(
        "--enable-native-access=ALL-UNNAMED",
        "-cp", $javaClasspath, "io.aither.sdk.runtime.JniBoundarySmokeTest"
    )
    $httpJavaTarget = "sdks\java\http\target"
    $dependencyClasspathFile = Join-Path $httpJavaTarget "test-classpath.txt"
    Invoke-External $maven.Source @(
        "-B", "-f", "sdks/java/http/pom.xml", "dependency:build-classpath",
        "-Dmdep.includeScope=test",
        "-Dmdep.outputFile=target/test-classpath.txt"
    )
    $dependencyClasspath = Get-Content -LiteralPath $dependencyClasspathFile -Raw
    $javaClasspathWithDependencies = "$httpJavaTarget\classes;$httpJavaTarget\test-classes;$javaClasspath;$dependencyClasspath"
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
        "-r", "benchmarks\requirements.txt"
    )
    $env:PYTHONDONTWRITEBYTECODE = "1"
    Write-Host "Running GPU-free benchmark integration tests..."
    Invoke-External $testPython @(
        "-m", "unittest", "discover", "-s", "benchmarks", "-p", "test_*.py"
    )

    Write-Host "All configured test and build steps passed."
} finally {
    if ($pythonEnvironment -and (Test-Path -LiteralPath $pythonEnvironment)) {
        Remove-Item -LiteralPath $pythonEnvironment -Recurse -Force
    }
    Pop-Location
}
