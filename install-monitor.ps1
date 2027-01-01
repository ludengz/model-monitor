[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$SkipStart,
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "ModelMonitor"),
    [string]$BridgeDir = (Join-Path $env:LOCALAPPDATA "ClaudeUsageHwinfoBridge")
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "scripts\windows-bridge.ps1")
if (!$SkipBuild) {
    & (Join-Path $PSScriptRoot "scripts\build-monitor.ps1") -BootstrapSdk
    if ($LASTEXITCODE -ne 0) { throw "Monitor build failed" }
}
$build = Join-Path $PSScriptRoot ".artifacts\monitor"
if (!(Test-Path (Join-Path $build "ModelMonitor.exe"))) { throw "Build the monitor first" }
$bridgeBuild = Join-Path $PSScriptRoot ".artifacts\bridge\$BridgeProgramName"
if (!(Test-Path $bridgeBuild)) { throw "Build the bridge first" }
$taskName = "Model Monitor"
$bridgeTaskName = "Claude Usage HWiNFO Codex Bridge"
$wscript = Join-Path $env:SystemRoot "System32\wscript.exe"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss-fff"
$release = Join-Path $InstallDir "releases\$stamp"
$backup = Join-Path $InstallDir "backups\$stamp"
New-Item -ItemType Directory -Path $release, $backup, $BridgeDir -Force | Out-Null
Copy-Item -Path (Join-Path $build '*') -Destination $release -Recurse
$bridgeProgram = Join-Path $BridgeDir $BridgeProgramName
$launcher = Join-Path $BridgeDir "hidden-bridge-launcher.vbs"
$existingBridgeTask = Get-ScheduledTask -TaskName $bridgeTaskName -ErrorAction SilentlyContinue
$existingMonitorTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
$existingBridgeAction = if ($existingBridgeTask) { Find-BridgeAction $existingBridgeTask $BridgeDir }
if ($existingBridgeTask -and !$existingBridgeAction) {
    throw "Existing bridge task does not match this project"
}
if ($existingMonitorTask -and !(@($existingMonitorTask.Actions | Where-Object { $_.Execute.StartsWith($InstallDir + '\', [StringComparison]::OrdinalIgnoreCase) }).Count)) {
    throw "Existing monitor task does not belong to this installation"
}
if ($existingBridgeTask) { Export-ScheduledTask -TaskName $bridgeTaskName | Set-Content (Join-Path $backup 'bridge-task.xml') }
if ($existingMonitorTask) { Export-ScheduledTask -TaskName $taskName | Set-Content (Join-Path $backup 'monitor-task.xml') }
$windowSettings = Join-Path $InstallDir 'window.json'
if (Test-Path $windowSettings) { Copy-Item -LiteralPath $windowSettings -Destination (Join-Path $backup 'window.json') }
# The program has the monitor's pages inside it. The files of the Node.js bridge, where
# there are any, stay as they are: a restore goes back to them.
$files = [ordered]@{
    $BridgeProgramName = $bridgeBuild
    'hidden-bridge-launcher.vbs' = Join-Path $PSScriptRoot 'scripts\hidden-bridge-launcher.vbs'
    'Lexend-OFL.txt' = Join-Path $PSScriptRoot 'monitor\fonts\OFL.txt'
}
$records = @()
foreach ($relative in $files.Keys) {
    $source = $files[$relative]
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

try {
    if ($existingMonitorTask) {
        # Disable first so the one-minute watchdog cannot relaunch the old release mid-update.
        Disable-ScheduledTask -TaskName $taskName | Out-Null
        $oldExe = $existingMonitorTask.Actions[0].Execute
        if (Test-Path $oldExe) { Start-Process -FilePath $oldExe -ArgumentList @('--quit', '--data-dir', ('"' + $InstallDir + '"')) -WindowStyle Hidden -Wait }
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    }
    Stop-Bridge $bridgeTaskName $BridgeDir
    foreach ($relative in $files.Keys) {
        $destination = Join-Path $BridgeDir $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
        $pending = $destination + '.pending-' + $stamp
        Copy-Item -LiteralPath $files[$relative] -Destination $pending
        if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($pending, $destination, (Join-Path $backup ($relative + '.replaced'))) }
        else { [IO.File]::Move($pending, $destination) }
    }
    $identity = Get-CurrentUserName
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    $carried = if ($existingBridgeAction) { Get-BridgeArguments $existingBridgeAction $BridgeDir } else { '' }
    $action = New-ScheduledTaskAction -Execute $wscript -Argument (Format-LauncherArguments $launcher $bridgeProgram $carried)
    if ($existingBridgeTask) {
        # Its triggers and settings stay; only what it runs changes.
        Set-ScheduledTask -TaskName $bridgeTaskName -Action $action | Out-Null
    } else {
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
            if ($page.StatusCode -eq 200 -and $snapshot.schemaVersion -eq 1 -and (Test-BridgeListening $BridgeDir)) { $healthy = $true; break }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    if (!$healthy) { throw 'Updated bridge did not serve the monitor and a valid usage snapshot' }

    $nexusSettings = Join-Path $env:ProgramData 'Nexus\settings.json'
    $nexus = $null
    try {
        if (Test-Path $nexusSettings) { $nexus = Get-Content -LiteralPath $nexusSettings -Raw | ConvertFrom-Json }
    } catch [UnauthorizedAccessException] {
        # Nexus can keep its folder to administrators. The option is a convenience, so it
        # stays as it is and the installation goes on.
        Write-Warning 'Nexus does not let this user read its settings. If the card is covered or pushed aside, turn off "Keep panel clear of other windows" in Nexus.'
    }
    if ($nexus) {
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
