[CmdletBinding()]
param([switch]$BootstrapSdk)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$sdkVersion = "10.0.401"
$sdkDir = Join-Path $root ".tools\dotnet"
$dotnet = Join-Path $sdkDir "dotnet.exe"
if (!(Test-Path -LiteralPath $dotnet)) {
    $globalDotnet = Get-Command dotnet.exe -ErrorAction SilentlyContinue
    if ($globalDotnet -and (& $globalDotnet.Source --list-sdks | Where-Object { $_ -match '^10\.' })) {
        $dotnet = $globalDotnet.Source
    }
    elseif ($BootstrapSdk) {
        New-Item -ItemType Directory -Path $sdkDir -Force | Out-Null
        $archive = Join-Path $root ".tools\dotnet-sdk-$sdkVersion.zip"
        $expected = "24b670ad3d923bfcf47df6c3b034152398b42f6dbc388e10d783aee1cfb5e5817d399fc0ae2a12cfa822a55e61d34830ccb15c50ef6efee437ab874bb7c79430"
        if (!(Test-Path -LiteralPath $archive)) {
            Invoke-WebRequest "https://builds.dotnet.microsoft.com/dotnet/Sdk/$sdkVersion/dotnet-sdk-$sdkVersion-win-x64.zip" -OutFile $archive
        }
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA512).Hash.ToLowerInvariant() -ne $expected) {
            throw "Downloaded SDK hash mismatch: $archive"
        }
        Expand-Archive -LiteralPath $archive -DestinationPath $sdkDir -Force
    }
    else {
        throw "Install .NET 10 SDK, or run this script with -BootstrapSdk for a project-local SDK."
    }
}
& (Join-Path $PSScriptRoot "build-bridge.ps1") -BootstrapSdk:$BootstrapSdk
$env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"
$env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = "1"
$env:DOTNET_GENERATE_ASPNET_CERTIFICATE = "false"
& $dotnet publish (Join-Path $root "desktop\ModelMonitor.csproj") -c Release -r win-x64 --self-contained true -o (Join-Path $root ".artifacts\monitor") --source https://api.nuget.org/v3/index.json --nologo
if ($LASTEXITCODE -ne 0) { throw "Monitor build failed" }
& $dotnet run --project (Join-Path $root "test\desktop\PlacementTests.csproj") -c Release
if ($LASTEXITCODE -ne 0) { throw "Monitor placement tests failed" }
