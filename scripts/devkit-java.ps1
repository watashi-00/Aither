# Devkit bootstrap for Java SDK contributors (issue #169).
# Stages the pinned native bundle into build/native (the layout Maven
# resources already read) so the Java SDK tests run with only JDK 17+ and
# Maven: no CMake, vcpkg or OpenSSL. Maven wrapper is a follow-up.
# Sources are pinned in devkit.json; platforms in native/platforms.json.
# A local bundle directory or .jar/.zip archive can be passed instead:
#   .\scripts\devkit-java.ps1 C:\path\to\bundle
param([string]$Bundle = $env:AITHER_DEVKIT_BUNDLE)
$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot
$javaDir = "windows-x86_64"

if (-not (Get-Command java -ErrorAction SilentlyContinue)) { throw "JDK 17+ is required." }
if (-not (Get-Command mvn -ErrorAction SilentlyContinue)) {
  Write-Warning "Maven not found; install Maven to run the tests (wrapper is a follow-up)."
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("aither-devkit-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
  if ($Bundle) {
    Write-Host "Using local bundle: $Bundle"
    if (Test-Path $Bundle -PathType Container) { Copy-Item -Recurse -Force "$Bundle\*" $work }
    elseif ($Bundle -match '\.(jar|zip)$') { Expand-Archive -Force $Bundle $work }
    else { throw "Unsupported bundle archive: $Bundle" }
  } else {
    $coord = "io.github.watashi-00:aither-sdk:0.3.0"
    if (Get-Command node -ErrorAction SilentlyContinue) {
      $coord = node -p "require('./devkit.json').sources['win32-x64'].maven"
    }
    $parts = $coord -split ":"
    $url = "https://repo1.maven.org/maven2/$($parts[0] -replace '\.','/')/$($parts[1])/$($parts[2])/$($parts[1])-$($parts[2]).jar"
    Write-Host "Downloading pinned native bundle from Maven Central: $coord"
    Invoke-WebRequest -Uri $url -OutFile "$work\bundle.jar"
    Expand-Archive -Force "$work\bundle.jar" $work
  }
  $src = @("$work\META-INF\aither\native\$javaDir", "$work\java\$javaDir", "$work\$javaDir", $work) |
    Where-Object { Get-ChildItem -Path $_ -Filter "*aither_java.*" -ErrorAction SilentlyContinue } |
    Select-Object -First 1
  if (-not $src) { throw "Bundle does not contain the $javaDir native library" }
  New-Item -ItemType Directory -Force -Path "build\native" | Out-Null
  Copy-Item -Recurse -Force "$src\*" "build\native"
  Write-Host "Native bundle staged at build\native ($javaDir)"
  Write-Host ""
  Write-Host "Run the Java SDK tests with:"
  Write-Host "  mvn -f sdks\aither-java\runtime\pom.xml test"
} finally {
  Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
