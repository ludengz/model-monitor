# What the installer and the restore script both need to know about the bridge: which
# scheduled task and which processes are this project's. Load it with a dot.
#
# The bridge was a Node.js script, codex-usage-bridge.js, in the same folder. An
# installation from that time keeps its files, and its task is pointed at the program.

$BridgeProgramName = 'model-monitor-bridge.exe'
$BridgeScriptName = 'codex-usage-bridge.js'

function Get-BridgePrograms([string]$BridgeDir) {
    return @((Join-Path $BridgeDir $BridgeProgramName), (Join-Path $BridgeDir $BridgeScriptName))
}

# The action of a task that runs the bridge in this folder, or nothing.
function Find-BridgeAction($Task, [string]$BridgeDir) {
    foreach ($action in @($Task.Actions)) {
        foreach ($program in Get-BridgePrograms $BridgeDir) {
            if ($action.Arguments -and $action.Arguments.Contains($program, [StringComparison]::OrdinalIgnoreCase)) { return $action }
        }
    }
}

# What an action passes to the bridge itself. The two bridges take the same arguments.
function Get-BridgeArguments($Action, [string]$BridgeDir) {
    foreach ($program in Get-BridgePrograms $BridgeDir) {
        $at = ([string]$Action.Arguments).IndexOf($program, [StringComparison]::OrdinalIgnoreCase)
        if ($at -ge 0) { return ([string]$Action.Arguments).Substring($at + $program.Length).TrimStart('"').Trim() }
    }
    return ''
}

# The arguments of wscript.exe, which starts the bridge without a console window.
function Format-LauncherArguments([string]$Launcher, [string]$Program, [string]$Arguments) {
    return ('//B //NoLogo "{0}" "{1}" {2}' -f $Launcher, $Program, $Arguments).Trim()
}

# The running bridges of this folder: the program by its path, the script by the path on
# the command line of its node.exe. Anything else, under any name, is not ours. Windows
# reports a program behind a junction under its real path, and its command line still
# begins with the path it was started by.
function Get-BridgeProcesses([string]$BridgeDir) {
    $program, $script = Get-BridgePrograms $BridgeDir
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name = 'node.exe' OR Name = '$BridgeProgramName'")) {
        $isProgram = $process.Name -eq $BridgeProgramName -and
            ($process.ExecutablePath -eq $program -or ([string]$process.CommandLine).TrimStart('"').StartsWith($program, [StringComparison]::OrdinalIgnoreCase))
        $isScript = $process.Name -eq 'node.exe' -and $process.CommandLine -and $process.CommandLine.Contains($script, [StringComparison]::OrdinalIgnoreCase)
        if ($isProgram -or $isScript) { $process }
    }
}

# Stops the task and its bridge, and keeps the watchdog from starting it again.
function Stop-Bridge([string]$TaskName, [string]$BridgeDir) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Disable-ScheduledTask -TaskName $TaskName | Out-Null
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    }
    foreach ($process in @(Get-BridgeProcesses $BridgeDir)) {
        & "$env:SystemRoot\System32\taskkill.exe" /PID $process.ProcessId /T /F | Out-Null
        # Its file cannot be replaced before it has ended.
        Wait-Process -Id $process.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
    }
}

# Whether the program in this folder is what answers on the port. Another bridge there
# would answer just as well.
function Test-BridgeListening([string]$BridgeDir, [int]$Port = 17777) {
    $owners = @(Get-NetTCPConnection -LocalAddress 127.0.0.1 -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | ForEach-Object { $_.OwningProcess })
    return @(Get-BridgeProcesses $BridgeDir | Where-Object { $_.Name -eq $BridgeProgramName -and $owners -contains $_.ProcessId }).Count -gt 0
}

function Get-CurrentUserName { return [Security.Principal.WindowsIdentity]::GetCurrent().Name }
