# Devkit bootstrap for JavaScript SDK contributors (issue #169).
# Stages the pinned native bundle into sdks/aither-js/prebuilds/win32-x64 so
# the SDK tests run with only Node.js >= 22: no CMake, vcpkg or OpenSSL.
# Bundle source is derived from VERSION; platforms in native/platforms.json.
# A local bundle directory or .tgz/.zip archive can be passed instead:
#   .\scripts\devkit-js.ps1 C:\path\to\bundle
#   $env:AITHER_DEVKIT_BUNDLE = "C:\path\to\bundle"; .\scripts\devkit-js.ps1
param([string]$Bundle = $env:AITHER_DEVKIT_BUNDLE)
$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot
$platform = "win32-x64"

if (-not (Get-Command node -ErrorAction SilentlyContinue)) { throw "Node.js >= 22 is required." }
$major = [int](node -p "process.versions.node.split('.')[0]")
if ($major -lt 22) { throw "Node.js >= 22 is required (found $(node --version))." }

$work = Join-Path ([IO.Path]::GetTempPath()) ("aither-devkit-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
  if ($Bundle) {
    Write-Host "Using local bundle: $Bundle"
    if (Test-Path $Bundle -PathType Container) { Copy-Item -Recurse -Force "$Bundle\*" $work }
    elseif ($Bundle -match '\.(tgz|tar\.gz)$') { tar -xzf $Bundle -C $work }
    elseif ($Bundle -match '\.zip$') { Expand-Archive -Force $Bundle $work }
    else { throw "Unsupported bundle archive: $Bundle" }
  } else {
    $pkg = "@aither-runtime/sdk-js-$platform@$(Get-Content -Raw VERSION | ForEach-Object { $_.Trim() })"
    Write-Host "Downloading pinned native bundle from npm: $pkg"
    Push-Location $work; npm pack $pkg --silent | Out-Null; Pop-Location
    tar -xzf (Get-ChildItem "$work\*.tgz" | Select-Object -First 1).FullName -C $work
  }
  # The published platform package (@aither-runtime/sdk-js-<platform>)
  # carries the binaries directly under package/prebuilds; workflow
  # artifacts and local bundles use prebuilds/<platform> instead.
  $src = @("$work\package\prebuilds\$platform", "$work\package\prebuilds", "$work\prebuilds\$platform", "$work\$platform", $work) |
    Where-Object { Test-Path (Join-Path $_ "aither_napi.node") } | Select-Object -First 1
  if (-not $src) { throw "Bundle does not contain prebuilds/$platform/aither_napi.node" }
  $dest = "sdks\aither-js\prebuilds\$platform"
  New-Item -ItemType Directory -Force -Path $dest | Out-Null
  Copy-Item -Recurse -Force "$src\*" $dest
  Write-Host "Native bundle staged at $dest"
  Write-Host ""
  Write-Host "Run the JavaScript SDK tests with:"
  Write-Host "  cd sdks\aither-js; npm ci; npm test"
} finally {
  Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
