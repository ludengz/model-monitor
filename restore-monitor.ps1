[CmdletBinding()]
param([string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'ModelMonitor'))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\windows-bridge.ps1')
$statePath = Join-Path $InstallDir 'installation.json'
$state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
if ($state.schemaVersion -ne 1) { throw 'Unsupported monitor installation record' }
if ($state.rolledBackAt) { Write-Host 'This installation has already been restored.'; return }
$exe = Join-Path $state.release 'ModelMonitor.exe'
$task = Get-ScheduledTask -TaskName 'Model Monitor' -ErrorAction SilentlyContinue
if ($task -and !$task.Actions[0].Execute.StartsWith($InstallDir + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Monitor task belongs to another application' }
# Disable before quitting so the one-minute watchdog cannot relaunch the window.
if ($task) { Disable-ScheduledTask -TaskName 'Model Monitor' | Out-Null }
if (Test-Path $exe) { Start-Process -FilePath $exe -ArgumentList @('--quit', '--data-dir', ('"' + $InstallDir + '"')) -WindowStyle Hidden -Wait }
if ($task) {
    Stop-ScheduledTask -TaskName 'Model Monitor' -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName 'Model Monitor' -Confirm:$false
}
foreach ($record in $state.files) {
    $destination = Join-Path $state.bridgeDir $record.relative
    $backup = Join-Path $state.backup $record.relative
    if ($record.existed -and (Test-Path $destination)) {
        if ((Get-FileHash $backup -Algorithm SHA256).Hash -ne $record.originalHash) { throw "Rollback backup changed: $($record.relative)" }
        $hash = (Get-FileHash $destination -Algorithm SHA256).Hash
        if ($hash -ne $record.deployedHash -and $hash -ne (Get-FileHash $backup -Algorithm SHA256).Hash) {
            throw "File has changed since deployment; refusing to overwrite: $($record.relative)"
        }
    }
}
# Whichever bridge runs now. The one started below is the one the old task names, so the
# two never run side by side.
Stop-Bridge 'Claude Usage HWiNFO Codex Bridge' $state.bridgeDir
foreach ($record in $state.files) {
    if ($record.existed) { Copy-Item -LiteralPath (Join-Path $state.backup $record.relative) -Destination (Join-Path $state.bridgeDir $record.relative) -Force }
}
if ($state.bridgeTaskExisted) {
    Register-ScheduledTask -TaskName 'Claude Usage HWiNFO Codex Bridge' -Xml (Get-Content (Join-Path $state.backup 'bridge-task.xml') -Raw) -Force | Out-Null
    Start-ScheduledTask -TaskName 'Claude Usage HWiNFO Codex Bridge'
} else {
    Unregister-ScheduledTask -TaskName 'Claude Usage HWiNFO Codex Bridge' -Confirm:$false -ErrorAction SilentlyContinue
}
if ($state.nexusChanged) {
    $nexus = Get-Content (Join-Path $env:ProgramData 'Nexus\settings.json') -Raw | ConvertFrom-Json
    $headers = @{ Authorization = 'Bearer ' + $nexus.auth.token }
    $body = @{ panel = @{ reserveMonitor = [bool]$state.nexusReserveMonitor } } | ConvertTo-Json -Compress
    Invoke-RestMethod 'http://127.0.0.1:9400/preferences' -Headers $headers -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 5 | Out-Null
}
if ($state.monitorTaskExisted) {
    Register-ScheduledTask -TaskName 'Model Monitor' -Xml (Get-Content (Join-Path $state.backup 'monitor-task.xml') -Raw) -Force | Out-Null
    Remove-Item -LiteralPath (Join-Path $InstallDir 'exited-session.txt') -ErrorAction SilentlyContinue
    Start-ScheduledTask -TaskName 'Model Monitor'
}
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Programs')) 'Model Monitor.lnk'
$oldShortcut = Join-Path $state.backup 'Model Monitor.lnk'
if (Test-Path $oldShortcut) { Copy-Item -LiteralPath $oldShortcut -Destination $shortcutPath -Force }
elseif (Test-Path $shortcutPath) {
    $shell = New-Object -ComObject WScript.Shell
    if ($shell.CreateShortcut($shortcutPath).TargetPath -eq $exe) { Remove-Item -LiteralPath $shortcutPath }
}
$previousState = Join-Path $state.backup 'previous-installation.json'
if (Test-Path $previousState) { Copy-Item -LiteralPath $previousState -Destination $statePath -Force }
else {
    $state | Add-Member -NotePropertyName rolledBackAt -NotePropertyValue ([DateTimeOffset]::UtcNow.ToString('o')) -Force
    $state | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $statePath -Encoding utf8
}
Write-Host 'Previous runtime configuration restored. Monitor files and backups were retained.' -ForegroundColor Green
