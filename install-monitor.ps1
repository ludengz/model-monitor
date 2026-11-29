[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$SkipStart,
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "ModelMonitor"),
    [string]$BridgeDir = (Join-Path $env:LOCALAPPDATA "ClaudeUsageHwinfoBridge")
)

$ErrorActionPreference = "Stop"
if (!$SkipBuild) {
    & (Join-Path $PSScriptRoot "scripts\build-monitor.ps1") -BootstrapSdk
    if ($LASTEXITCODE -ne 0) { throw "Monitor build failed" }
}
$build = Join-Path $PSScriptRoot ".artifacts\monitor"
if (!(Test-Path (Join-Path $build "ModelMonitor.exe"))) { throw "Build the monitor first" }
$taskName = "Model Monitor"
$bridgeTaskName = "Claude Usage HWiNFO Codex Bridge"
$node = (Get-Command node.exe -ErrorAction Stop).Source
$wscript = Join-Path $env:SystemRoot "System32\wscript.exe"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss-fff"
$release = Join-Path $InstallDir "releases\$stamp"
$backup = Join-Path $InstallDir "backups\$stamp"
New-Item -ItemType Directory -Path $release, $backup, $BridgeDir -Force | Out-Null
Copy-Item -Path (Join-Path $build '*') -Destination $release -Recurse
$bridgeScript = Join-Path $BridgeDir "codex-usage-bridge.js"
$launcher = Join-Path $BridgeDir "hidden-bridge-launcher.vbs"
$existingBridgeTask = Get-ScheduledTask -TaskName $bridgeTaskName -ErrorAction SilentlyContinue
$existingMonitorTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($existingBridgeTask -and !(@($existingBridgeTask.Actions | Where-Object { $_.Arguments -and $_.Arguments.Contains($bridgeScript, [StringComparison]::OrdinalIgnoreCase) }).Count)) {
    throw "Existing bridge task does not match this project"
}
if ($existingMonitorTask -and !(@($existingMonitorTask.Actions | Where-Object { $_.Execute.StartsWith($InstallDir + '\', [StringComparison]::OrdinalIgnoreCase) }).Count)) {
    throw "Existing monitor task does not belong to this installation"
}
if ($existingBridgeTask) { Export-ScheduledTask -TaskName $bridgeTaskName | Set-Content (Join-Path $backup 'bridge-task.xml') }
if ($existingMonitorTask) { Export-ScheduledTask -TaskName $taskName | Set-Content (Join-Path $backup 'monitor-task.xml') }
$windowSettings = Join-Path $InstallDir 'window.json'
if (Test-Path $windowSettings) { Copy-Item -LiteralPath $windowSettings -Destination (Join-Path $backup 'window.json') }
$files = @('codex-usage-bridge.js', 'monitor\index.html', 'monitor\monitor.css', 'monitor\model.js', 'monitor\monitor.js', 'monitor\tray.html', 'monitor\tray.css', 'monitor\tray.js', 'monitor\fonts\Lexend.ttf', 'monitor\fonts\OFL.txt')
$records = @()
foreach ($relative in $files) {
    $source = Join-Path $PSScriptRoot $relative
    $destination = Join-Path $BridgeDir $relative
    $saved = Join-Path $backup $relative
    $exists = Test-Path -LiteralPath $destination
    if ($exists) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force | Out-Null
        Copy-Item -LiteralPath $destination -Destination $saved
    }
    $records += [pscustomobject]@{ relative = $relative; existed = $exists; originalHash = $(if ($exists) { (Get-FileHash $saved -Algorithm SHA256).Hash } else { $null }); deployedHash = (Get-FileHash $source -Algorithm SHA256).Hash }
}
$state = [ordered]@{
    schemaVersion = 1; installedAt = [DateTimeOffset]::UtcNow.ToString('o'); installDir = $InstallDir
    bridgeDir = $BridgeDir; release = $release; backup = $backup; files = $records
    bridgeTaskExisted = [bool]$existingBridgeTask; monitorTaskExisted = [bool]$existingMonitorTask
    nexusReserveMonitor = $null; nexusChanged = $false
}
$statePath = Join-Path $InstallDir 'installation.json'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Programs')) 'Model Monitor.lnk'
$shell = New-Object -ComObject WScript.Shell
if (Test-Path $shortcutPath) {
    $priorShortcut = $shell.CreateShortcut($shortcutPath)
    if (!$priorShortcut.TargetPath.StartsWith($InstallDir + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Start menu shortcut belongs to another application' }
    Copy-Item -LiteralPath $shortcutPath -Destination (Join-Path $backup 'Model Monitor.lnk')
}
if (Test-Path $statePath) { Copy-Item -LiteralPath $statePath -Destination (Join-Path $backup 'previous-installation.json') }
function Save-InstallState { $state | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $statePath -Encoding utf8 }
Save-InstallState

function Stop-BridgeForUpdate {
    if (Get-ScheduledTask -TaskName $bridgeTaskName -ErrorAction SilentlyContinue) { Disable-ScheduledTask -TaskName $bridgeTaskName | Out-Null }
    Stop-ScheduledTask -TaskName $bridgeTaskName -ErrorAction SilentlyContinue
    $processes = Get-CimInstance Win32_Process -Filter "Name = 'node.exe'"
    foreach ($process in $processes) {
        if ($process.CommandLine -and $process.CommandLine.Contains($bridgeScript, [StringComparison]::OrdinalIgnoreCase)) {
            & "$env:SystemRoot\System32\taskkill.exe" /PID $process.ProcessId /T /F | Out-Null
        }
    }
}

try {
    if ($existingMonitorTask) {
        # Disable first so the one-minute watchdog cannot relaunch the old release mid-update.
        Disable-ScheduledTask -TaskName $taskName | Out-Null
        $oldExe = $existingMonitorTask.Actions[0].Execute
        if (Test-Path $oldExe) { Start-Process -FilePath $oldExe -ArgumentList @('--quit', '--data-dir', ('"' + $InstallDir + '"')) -WindowStyle Hidden -Wait }
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    }
    Stop-BridgeForUpdate
    foreach ($relative in $files) {
        $destination = Join-Path $BridgeDir $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
        $pending = $destination + '.pending-' + $stamp
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $relative) -Destination $pending
        if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($pending, $destination, (Join-Path $backup ($relative + '.replaced'))) }
        else { [IO.File]::Move($pending, $destination) }
    }
    if (!(Test-Path $launcher)) { Copy-Item (Join-Path $PSScriptRoot 'scripts\hidden-bridge-launcher.vbs') $launcher }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    if (!$existingBridgeTask) {
        $action = New-ScheduledTaskAction -Execute $wscript -Argument ('//B //NoLogo "{0}" "{1}" "{2}"' -f $launcher, $node, $bridgeScript)
        $watchdog = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $bridgeTaskName -Action $action -Trigger @($trigger, $watchdog) -Principal $principal -Settings $settings -Description 'Provides local sanitized model usage.' | Out-Null
    }
    Enable-ScheduledTask -TaskName $bridgeTaskName | Out-Null
    Start-ScheduledTask -TaskName $bridgeTaskName
    $healthy = $false
    $deadline = (Get-Date).AddSeconds(35)
    while ((Get-Date) -lt $deadline) {
        try {
            $page = Invoke-WebRequest 'http://127.0.0.1:17777/monitor' -TimeoutSec 2
            $snapshot = Invoke-RestMethod 'http://127.0.0.1:17777/usage.json' -TimeoutSec 2
            if ($page.StatusCode -eq 200 -and $snapshot.schemaVersion -eq 1) { $healthy = $true; break }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    if (!$healthy) { throw 'Updated bridge did not serve the monitor and a valid usage snapshot' }

    $nexusSettings = Join-Path $env:ProgramData 'Nexus\settings.json'
    if (Test-Path $nexusSettings) {
        $nexus = Get-Content -LiteralPath $nexusSettings -Raw | ConvertFrom-Json
        $headers = @{ Authorization = 'Bearer ' + $nexus.auth.token }
        $preferences = Invoke-RestMethod 'http://127.0.0.1:9400/preferences' -Headers $headers -TimeoutSec 5
        $state.nexusReserveMonitor = $preferences.panel.reserveMonitor
        if ($preferences.panel.reserveMonitor -eq $true) {
            $state.nexusChanged = $true
            Save-InstallState
            Invoke-RestMethod 'http://127.0.0.1:9400/preferences' -Headers $headers -Method Post -ContentType 'application/json' -Body '{"panel":{"reserveMonitor":false}}' -TimeoutSec 5 | Out-Null
            $verified = Invoke-RestMethod 'http://127.0.0.1:9400/preferences' -Headers $headers -TimeoutSec 5
            if ($verified.panel.reserveMonitor -ne $false) { throw 'Nexus window coexistence setting did not apply' }
        }
        $headers = $null
        $nexus = $null
    }
    $exe = Join-Path $release 'ModelMonitor.exe'
    # --auto lets a tray Exit suppress automatic relaunches for the rest of the logon.
    $action = New-ScheduledTaskAction -Execute $exe -Argument ('--auto --data-dir "{0}"' -f $InstallDir)
    # The watchdog restarts the window after a WebView2/GPU failure (for example a
    # graphics driver reinstall); MultipleInstances IgnoreNew and the app mutex prevent duplicates.
    $monitorWatchdog = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($trigger, $monitorWatchdog) -Principal $principal -Settings $settings -Description 'Displays model usage on the Y70 without modifying Nexus.' -Force | Out-Null
    Enable-ScheduledTask -TaskName $taskName | Out-Null
    Remove-Item -LiteralPath (Join-Path $InstallDir 'exited-session.txt') -ErrorAction SilentlyContinue
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $exe
    $shortcut.Arguments = '--data-dir "{0}"' -f $InstallDir
    $shortcut.Save()
    Save-InstallState
    if (!$SkipStart) { Start-ScheduledTask -TaskName $taskName }
    Write-Host "Model Monitor installed. Rollback backup: $backup" -ForegroundColor Green
} catch {
    Write-Warning 'Installation failed; restoring the previous bridge and monitor configuration.'
    & (Join-Path $PSScriptRoot 'restore-monitor.ps1') -InstallDir $InstallDir
    throw
}
