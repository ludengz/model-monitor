# A pretend Windows for test/windows-install.test.js: scheduled tasks, processes, a port
# and shortcuts that exist only in this PowerShell process. Functions come before cmdlets
# of the same name, so the install and restore scripts run as they are.
param([Parameter(Mandatory)][string]$Steps)

$ErrorActionPreference = 'Stop'
$global:Tasks = @{}
$global:Processes = [Collections.ArrayList]@()
$global:NextId = 1000
$global:Killed = Join-Path $env:SystemRoot 'killed'
$global:NewBridgeFails = $false

function global:Add-TestProcess([string]$Name, [string]$Path, [string]$CommandLine) {
    $global:NextId++
    $null = $global:Processes.Add([pscustomobject]@{ Name = $Name; ExecutablePath = $Path; CommandLine = $CommandLine; ProcessId = $global:NextId })
}
function global:Get-LiveProcesses {
    $ended = if (Test-Path $global:Killed) { @(Get-Content $global:Killed) } else { @() }
    return @($global:Processes | Where-Object { $ended -notcontains [string]$_.ProcessId })
}
function global:Get-CimInstance { param($ClassName, $Filter) @(Get-LiveProcesses | Where-Object { $Filter.Contains("'" + $_.Name + "'") }) }
function global:Wait-Process { param($Id, $Timeout) }
function global:Start-Sleep { param($Milliseconds) }

function global:New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{ Execute = $Execute; Arguments = $Argument } }
function global:New-ScheduledTaskTrigger { param([switch]$AtLogOn, [switch]$Once, $User, $At, $RepetitionInterval) if ($AtLogOn) { 'logon' } else { "every $($RepetitionInterval.TotalMinutes) min" } }
function global:New-ScheduledTaskPrincipal { 'principal' }
function global:New-ScheduledTaskSettingsSet { 'settings' }
function global:Get-ScheduledTask { [CmdletBinding()] param($TaskName) $global:Tasks[$TaskName] }
function global:Export-ScheduledTask { param($TaskName) $global:Tasks[$TaskName] | ConvertTo-Json -Depth 5 -Compress }
function global:Register-ScheduledTask {
    param($TaskName, $Action, $Trigger, $Principal, $Settings, $Description, $Xml, [switch]$Force)
    if ($global:Tasks[$TaskName] -and !$Force) { throw "The task $TaskName exists already" }
    $global:Tasks[$TaskName] = if ($Xml) { $Xml | ConvertFrom-Json } else { [pscustomobject]@{ TaskName = $TaskName; Actions = @($Action); Triggers = @($Trigger); Enabled = $true } }
}
function global:Set-ScheduledTask { param($TaskName, $Action) $global:Tasks[$TaskName].Actions = @($Action) }
function global:Enable-ScheduledTask { param($TaskName) $global:Tasks[$TaskName].Enabled = $true }
function global:Disable-ScheduledTask { param($TaskName) $global:Tasks[$TaskName].Enabled = $false }
function global:Stop-ScheduledTask { [CmdletBinding()] param($TaskName) }
function global:Unregister-ScheduledTask { [CmdletBinding()] param($TaskName, [switch]$Confirm) $global:Tasks.Remove($TaskName) }
function global:Start-ScheduledTask {
    param($TaskName)
    $task = $global:Tasks[$TaskName]
    if (!$task.Enabled) { throw "The task $TaskName is disabled" }
    $command = [string]$task.Actions[0].Arguments
    $parts = @([regex]::Matches($command, '"([^"]*)"') | ForEach-Object { $_.Groups[1].Value })
    if ($command.Contains('model-monitor-bridge.exe')) { if (!$global:NewBridgeFails) { Add-TestProcess 'model-monitor-bridge.exe' ($parts[1] -replace '^.*ClaudeUsageHwinfoBridge', $(if ($global:Junction) { $global:Junction } else { '$0' })) ('"{0}" started by hidden-bridge-launcher' -f $parts[1]) } }
    elseif ($command.Contains('codex-usage-bridge.js')) { Add-TestProcess 'node.exe' 'C:\node\node.exe' $command }
}
function global:Get-Bridges { @(Get-LiveProcesses | Where-Object { $_.CommandLine -match 'hidden-bridge-launcher' }) }
function global:Get-NetTCPConnection { [CmdletBinding()] param($LocalAddress, $LocalPort, $State) Get-Bridges | Select-Object -First 1 | ForEach-Object { [pscustomobject]@{ OwningProcess = $_.ProcessId } } }
function global:Invoke-WebRequest { param($Uri, $TimeoutSec) if (!(Get-Bridges)) { throw 'refused' } [pscustomobject]@{ StatusCode = 200 } }
function global:Invoke-RestMethod { param($Uri, $TimeoutSec) if (!(Get-Bridges)) { throw 'refused' } [pscustomobject]@{ schemaVersion = 1 } }
function global:Start-Process { }
function global:New-Object {
    param($ComObject)
    $shell = [pscustomobject]@{}
    $shell | Add-Member ScriptMethod CreateShortcut {
        param($path)
        $link = [pscustomobject]@{ Path = $path; TargetPath = ''; Arguments = '' }
        if (Test-Path $path) { $link.TargetPath = (Get-Content $path -Raw).Trim() }
        $link | Add-Member ScriptMethod Save { Set-Content $this.Path $this.TargetPath } -PassThru
    }
    return $shell
}
# The time that passes while a bridge is waited for.
$global:Clock = [DateTime]'2027-01-01'
function global:Get-Date {
    param($Format)
    $global:Clock = $global:Clock.AddSeconds(1)
    if ($Format) { $global:Clock.ToString($Format) } else { $global:Clock }
}
function global:Show-State([string]$Name, [string]$Problem) {
    $tasks = [ordered]@{}
    foreach ($key in ($global:Tasks.Keys | Sort-Object)) {
        $task = $global:Tasks[$key]
        $tasks[$key] = [ordered]@{ execute = $task.Actions[0].Execute; arguments = $task.Actions[0].Arguments; triggers = @($task.Triggers); enabled = $task.Enabled }
    }
    $line = [ordered]@{ step = $Name; problem = $Problem; tasks = $tasks; processes = @(Get-LiveProcesses | ForEach-Object { "$($_.Name) $($_.ExecutablePath)" }) }
    [Console]::Out.WriteLine('STATE ' + ($line | ConvertTo-Json -Depth 6 -Compress))
}
& $Steps
