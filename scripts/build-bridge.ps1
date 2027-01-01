# Builds the usage bridge into .artifacts\bridge.
[CmdletBinding()]
param([switch]$BootstrapSdk)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
# Rust for Windows links with Microsoft's tools, and one dependency is partly C.
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$found = (Test-Path -LiteralPath $vswhere) -and (& $vswhere -products * -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
if (!$found) {
    throw 'The Visual Studio C++ build tools are needed to build the bridge. Install them with: winget install Microsoft.VisualStudio.2022.BuildTools --override "--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"'
}
if ($BootstrapSdk) { $env:RUST_BOOTSTRAP = '1' }
$target = Join-Path $root 'bridge\target'
& (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'cargo.ps1') build --release --locked --bin model-monitor-bridge --target-dir $target
if ($LASTEXITCODE -ne 0) { throw 'Bridge build failed' }
$output = Join-Path $root '.artifacts\bridge'
New-Item -ItemType Directory -Path $output -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $target 'release\model-monitor-bridge.exe') -Destination $output -Force
