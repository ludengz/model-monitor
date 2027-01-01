$ErrorActionPreference = "Stop"

$files = @(
    Get-ChildItem -LiteralPath $PSScriptRoot -Filter "*.ps1" -File
    Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "..") -Filter "*.ps1" -File
    Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "../test/windows") -Filter "*.ps1" -File
)
$hasErrors = $false

foreach ($file in $files) {
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $file.FullName,
        [ref]$tokens,
        [ref]$errors
    ) | Out-Null
    foreach ($parseError in $errors) {
        Write-Error ("{0}:{1}: {2}" -f $file.FullName, $parseError.Extent.StartLineNumber, $parseError.Message)
        $hasErrors = $true
    }
}

if ($hasErrors) {
    exit 1
}

Write-Host ("PowerShell syntax check passed ({0} files)" -f $files.Count)
