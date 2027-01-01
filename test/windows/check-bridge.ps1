# The bridge on a real Windows: hidden start from a scheduled task, upgrade of a Node.js
# task, ownership of processes, locks, and the way back. It has its own task, folder and
# port, and touches no installation, login or provider. About a minute; no admin rights.
#   pwsh -File scripts/cargo.ps1 build --release --locked --bins --examples
#   npm run bridge:check-windows
[CmdletBinding()]
param([string]$Programs = (Join-Path $PSScriptRoot '..\..\bridge\target\release'), [int]$Port = 18777)

$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'This check is for Windows' }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repo 'scripts\windows-bridge.ps1')
$Programs = (Resolve-Path $Programs).Path
$id = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$task = "Model Monitor Bridge Check $id"
# With a space, as many user names have one.
$work = Join-Path $env:TEMP "model monitor check $id"
$bridgeDir = Join-Path $work 'bridge'
$elsewhere = Join-Path $work 'elsewhere'
$data = Join-Path $work 'data'
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$launcher = Join-Path $bridgeDir 'hidden-bridge-launcher.vbs'
$others = @()

function Assert([bool]$Condition, [string]$What) {
    if (!$Condition) { throw "FAILED: $What" }
    Write-Host "ok   $What" -ForegroundColor Green
}
function Wait-Until([string]$What, [scriptblock]$Check, [int]$Seconds = 20) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try { if (& $Check) { Assert $true $What; return } } catch { }
        Start-Sleep -Milliseconds 200
    }
    Assert $false $What
}
function Get-Usage { Invoke-RestMethod "http://127.0.0.1:$Port/usage.json" -TimeoutSec 2 }

try {
    New-Item -ItemType Directory -Path $bridgeDir, $elsewhere, $data | Out-Null
    Copy-Item (Join-Path $Programs 'model-monitor-bridge.exe') $bridgeDir
    Copy-Item (Join-Path $Programs 'model-monitor-bridge.exe') $elsewhere
    Copy-Item (Join-Path $repo 'scripts\hidden-bridge-launcher.vbs') $launcher
    $fake = Join-Path $work 'fake codex.exe'
    Copy-Item (Join-Path $Programs 'examples\fake-codex.exe') $fake
    # A .cmd in front, as npm makes one: ending Codex then means ending a tree.
    $codex = Join-Path $work 'codex.cmd'
    Set-Content -LiteralPath $codex -Encoding ascii -Value @('@echo off', "set FAKE_CODEX_RESULT=$work\codex.json", """$fake"" %*")
    Set-Content -LiteralPath (Join-Path $work 'codex.json') -Value '{"rateLimits":{"limitId":"codex","primary":{"usedPercent":6,"windowDurationMins":300,"resetsAt":1800000000}}}'
    # A login without a token: nothing can be asked of a provider.
    Set-Content -LiteralPath (Join-Path $work 'claude.json') -Value '{}'
    # A task has no environment of its own, so these go through the user's for the length
    # of this check's own processes: a second launcher sets them.
    $start = Join-Path $bridgeDir 'start.cmd'
    Set-Content -LiteralPath $start -Encoding ascii -Value @(
        '@echo off', "set CODEX_COMMAND=$codex", "set CLAUDE_CREDENTIALS_PATH=$work\claude.json", 'set CLAUDE_USAGE_CACHE_PATH=0', "set KIMI_CREDENTIALS_PATH=$work\none.json", '%*'
    )
    $own = "--output ""$data\usage.json"" --log ""$data\bridge.log"" --port $Port --no-antigravity"

    # A task from the time of the Node.js bridge, whose script here only waits.
    $node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
    $principal = New-ScheduledTaskPrincipal -UserId (Get-CurrentUserName) -LogonType Interactive -RunLevel Limited
    $script = Join-Path $bridgeDir $BridgeScriptName
    Set-Content -LiteralPath $script -Value 'setTimeout(() => {}, 120000)'
    $oldRuntime = if ($node) { $node } else { 'node.exe' }
    $action = New-ScheduledTaskAction -Execute $wscript -Argument (Format-LauncherArguments $launcher $oldRuntime """$script""")
    Register-ScheduledTask -TaskName $task -Action $action -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(1)) -Principal $principal | Out-Null
    $xml = Export-ScheduledTask -TaskName $task
    Assert ([bool](Find-BridgeAction (Get-ScheduledTask -TaskName $task) $bridgeDir)) 'the task of the Node.js bridge is recognized'
    if ($node) {
        Start-ScheduledTask -TaskName $task
        Wait-Until 'the Node.js bridge runs' { @(Get-BridgeProcesses $bridgeDir).Count -eq 1 }
        # The same script name in another folder is not ours.
        Copy-Item $script (Join-Path $elsewhere $BridgeScriptName)
        $others += Start-Process $node -ArgumentList ('"{0}"' -f (Join-Path $elsewhere $BridgeScriptName)) -WindowStyle Hidden -PassThru
    }
    $others += Start-Process (Join-Path $elsewhere $BridgeProgramName) -ArgumentList "--output ""$work\other\usage.json"" --log ""$work\other\bridge.log"" --port $($Port + 1) --no-antigravity" -WindowStyle Hidden -PassThru `
        -Environment @{ CODEX_COMMAND = $codex; CLAUDE_CREDENTIALS_PATH = "$work\claude.json"; CLAUDE_USAGE_CACHE_PATH = '0'; KIMI_CREDENTIALS_PATH = "$work\none.json" }

    Stop-Bridge $task $bridgeDir
    Assert (@(Get-BridgeProcesses $bridgeDir).Count -eq 0) 'the Node.js bridge is stopped'
    Assert (@($others | Where-Object { $_.HasExited }).Count -eq 0) 'processes of the same names elsewhere keep running'

    # cmd.exe comes between for the environment; the program's own path is what counts.
    $action = New-ScheduledTaskAction -Execute $wscript -Argument ('//B //NoLogo "{0}" "{1}" "{2}" {3}' -f $launcher, $start, (Join-Path $bridgeDir $BridgeProgramName), $own)
    Set-ScheduledTask -TaskName $task -Action $action | Out-Null
    Enable-ScheduledTask -TaskName $task | Out-Null
    Start-ScheduledTask -TaskName $task
    Wait-Until 'the new bridge serves a reading from Codex' { (Get-Usage).codex.status -eq 'ok' }
    Assert (Test-BridgeListening $bridgeDir $Port) 'the program in this folder holds the port'
    $bridge = @(Get-BridgeProcesses $bridgeDir)
    Assert ($bridge.Count -eq 1) 'one bridge runs'
    Assert ((Get-Process -Id $bridge[0].ProcessId).MainWindowHandle -eq 0) 'it has no window'
    Assert ((Invoke-WebRequest "http://127.0.0.1:$Port/monitor/tray" -TimeoutSec 2).StatusCode -eq 200) 'the pages are served'

    # A second start steps aside and leaves the first one alone.
    $second = Start-Process $start -ArgumentList ('"{0}" {1}' -f (Join-Path $bridgeDir $BridgeProgramName), $own) -WindowStyle Hidden -PassThru -Wait
    Assert ($second.ExitCode -eq 0) 'a second bridge steps aside'
    Assert ((Get-Usage).codex.status -eq 'ok') 'the first one goes on'

    $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($bridge[0].ProcessId)")
    Stop-Bridge $task $bridgeDir
    Assert (@(Get-BridgeProcesses $bridgeDir).Count -eq 0) 'the new bridge is stopped'
    Wait-Until 'what it started ended with it' { @($children | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }).Count -eq 0 } 5
    Assert (Test-Path (Join-Path $data 'bridge.lock')) 'a stopped bridge leaves its lock'
    Enable-ScheduledTask -TaskName $task | Out-Null
    Start-ScheduledTask -TaskName $task
    Wait-Until 'the next one takes the lock over' { (Get-Usage).codex.status -eq 'ok' }
    Stop-Bridge $task $bridgeDir

    Register-ScheduledTask -TaskName $task -Xml $xml -Force | Out-Null
    Assert ((Get-ScheduledTask -TaskName $task).Actions[0].Arguments.Contains($script)) 'the old task is back'
    if ($node) {
        Start-ScheduledTask -TaskName $task
        Wait-Until 'the Node.js bridge runs again' { @(Get-BridgeProcesses $bridgeDir | Where-Object Name -eq 'node.exe').Count -eq 1 }
        Stop-Bridge $task $bridgeDir
    }
    Write-Host 'The Windows check passed.' -ForegroundColor Green
} finally {
    Stop-Bridge $task $bridgeDir
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    foreach ($other in $others) { & "$env:SystemRoot\System32\taskkill.exe" /PID $other.Id /T /F 2>$null | Out-Null }
    Start-Sleep -Milliseconds 500
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
