# Regenerates desktop/ModelMonitor.ico from IconArt.cs, the same drawing code the
# app uses for its live tray icon. Run after changing the brand artwork:
#   pwsh -NoProfile -File desktop/make-icon.ps1
[CmdletBinding()]
param([string]$PreviewDir)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -Path (Join-Path $PSScriptRoot 'IconArt.cs') -ReferencedAssemblies @(
    'System.Drawing', 'System.Drawing.Common', 'System.Drawing.Primitives', 'System.Linq', 'System.Collections',
    'System.Runtime.InteropServices', 'System.Private.Windows.GdiPlus', 'System.Private.Windows.Core')
$icon = Join-Path $PSScriptRoot 'ModelMonitor.ico'
[ModelMonitor.IconArt]::WriteIco($icon)
Write-Host "Wrote $icon"
if ($PreviewDir) {
    New-Item -ItemType Directory -Path $PreviewDir -Force | Out-Null
    foreach ($size in [ModelMonitor.IconArt]::IcoSizes) {
        $image = [ModelMonitor.IconArt]::Brand($size)
        try { $image.Save((Join-Path $PreviewDir "brand-$size.png"), [System.Drawing.Imaging.ImageFormat]::Png) }
        finally { $image.Dispose() }
    }
}
