# Runs cargo for the usage bridge, from any folder; see scripts/cargo.sh, its counterpart:
#   pwsh -File scripts/cargo.ps1 test
# With RUST_BOOTSTRAP=1 a missing toolchain is downloaded into .tools\rust, through a
# rustup-init whose checksum is pinned here.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tools = Join-Path $root '.tools\rust'
$rustupVersion = '1.29.4'
$expected = '0dc87b5146cae6cc2f7dd73ba0c44d5937cdbb50b3937d6a5bb3b9a8f303876b'

$cargo = (Get-Command cargo.exe -ErrorAction SilentlyContinue).Source
if (!$cargo) {
    $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
    $cargo = Join-Path $cargoHome 'bin\cargo.exe'
}
if (!(Test-Path -LiteralPath $cargo)) {
    $env:RUSTUP_HOME = Join-Path $tools 'rustup'
    $env:CARGO_HOME = Join-Path $tools 'cargo'
    $cargo = Join-Path $env:CARGO_HOME 'bin\cargo.exe'
    if (!(Test-Path -LiteralPath $cargo)) {
        if ($env:RUST_BOOTSTRAP -ne '1') {
            throw 'Rust was not found. Install it from https://rustup.rs, or set RUST_BOOTSTRAP=1 to download a copy into .tools\rust.'
        }
        New-Item -ItemType Directory -Path $tools -Force | Out-Null
        $installer = Join-Path $tools 'rustup-init.exe'
        Invoke-WebRequest "https://static.rust-lang.org/rustup/archive/$rustupVersion/x86_64-pc-windows-msvc/rustup-init.exe" -OutFile $installer
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $expected) {
            Remove-Item -LiteralPath $installer
            throw 'The downloaded Rust installer does not match its pinned checksum.'
        }
        & $installer -y --no-modify-path --profile minimal --default-toolchain none
        if ($LASTEXITCODE -ne 0) { throw 'Rust could not be installed' }
        Remove-Item -LiteralPath $installer
    }
}

# rustup picks the toolchain by the current folder.
Push-Location (Join-Path $root 'bridge')
try { & $cargo @args } finally { Pop-Location }
exit $LASTEXITCODE
