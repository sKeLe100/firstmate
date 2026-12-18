# fm-windows-startup-inventory.ps1 - list everything that starts on its own on
# this Windows PC, so its startup can be tidied by hand. It only reads: it never
# turns anything off, deletes anything or changes a setting.
# docs/windows-restart-recovery.md is the guide.
#
# Usage (Windows PowerShell 5.1 or later):
#   .\fm-windows-startup-inventory.ps1 [-OutFile PATH]
#
# It lists four things and writes them to a text file as well as the screen:
#   1. Startup apps: Startup-folder shortcuts and registry Run entries, with
#      whether Task Manager has each one turned on or off.
#   2. Scheduled tasks outside Windows' own \Microsoft\ folder, with their
#      triggers, what they run, and how their last run ended.
#   3. Services that start automatically and whose program is outside
#      C:\Windows, which is where most added services live.
#   4. The WSL distributions and whether each is running.
# Run it in an elevated PowerShell to also see scheduled tasks that belong to
# other accounts; without that it still lists this account's items.
#
# Options:
#   -OutFile PATH   report file (default: startup-inventory-<PC>-<date>.txt on
#                   this account's Desktop)
[CmdletBinding()]
param(
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Continue'

if (-not $OutFile) {
    $stamp = Get-Date -Format 'yyyy-MM-dd-HHmm'
    $desktop = [Environment]::GetFolderPath('Desktop')
    $OutFile = Join-Path $desktop ("startup-inventory-{0}-{1}.txt" -f $env:COMPUTERNAME, $stamp)
}

$lines = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$Text = '') { $lines.Add($Text) }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

Add-Line ("Startup inventory for {0}, {1}" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyy-MM-dd HH:mm'))
Add-Line ("Run as administrator: {0}" -f $isAdmin)
Add-Line 'Nothing was changed.'

# --- 1. Startup apps -------------------------------------------------------
# Task Manager keeps each app's on/off state under StartupApproved. The first
# byte of the value is even (02, 06) when on and odd (03, 07) when off.
function Get-StartupApprovedState([string]$Name) {
    $roots = 'HKCU:', 'HKLM:'
    $subs = 'Run', 'Run32', 'StartupFolder'
    foreach ($root in $roots) {
        foreach ($sub in $subs) {
            $key = "$root\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$sub"
            $item = Get-ItemProperty -LiteralPath $key -Name $Name -ErrorAction SilentlyContinue
            if ($item -and $item.$Name -is [byte[]] -and $item.$Name.Length -gt 0) {
                if (($item.$Name[0] % 2) -eq 0) { return 'on' } else { return 'off' }
            }
        }
    }
    return 'on'
}

Add-Line
Add-Line '== 1. Startup apps (Startup folders and Run entries)'
$apps = @(Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction SilentlyContinue)
if ($apps.Count -eq 0) {
    Add-Line '  none'
} else {
    foreach ($app in ($apps | Sort-Object Location, Name)) {
        $lookup = $app.Name
        if ($app.Location -like '*Startup*' -and $app.Command) {
            $leaf = Split-Path -Leaf $app.Command
            if ($leaf -like '*.lnk') { $lookup = $leaf }
        }
        $state = Get-StartupApprovedState $lookup
        Add-Line ("  [{0}] {1}" -f $state, $app.Name)
        Add-Line ("      runs: {0}" -f $app.Command)
        Add-Line ("      from: {0} ({1})" -f $app.Location, $app.User)
    }
}

# --- 2. Scheduled tasks ----------------------------------------------------
function Format-Trigger($t) {
    $kind = $t.CimClass.CimClassName -replace '^MSFT_Task', '' -replace 'Trigger$', ''
    switch ($kind) {
        'Logon' { 'at sign-in' }
        'Boot' { 'at startup' }
        'Daily' { 'daily' }
        'Weekly' { 'weekly' }
        'Time' { 'once or repeating' }
        'Idle' { 'when idle' }
        'SessionStateChange' { 'on lock or unlock' }
        'Event' { 'on an event' }
        '' { 'other' }
        default { $kind }
    }
}

Add-Line
Add-Line '== 2. Scheduled tasks outside \Microsoft\'
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })
if ($tasks.Count -eq 0) {
    Add-Line '  none'
} else {
    foreach ($task in ($tasks | Sort-Object TaskPath, TaskName)) {
        $info = Get-ScheduledTaskInfo -InputObject $task -ErrorAction SilentlyContinue
        $triggers = @($task.Triggers | ForEach-Object { Format-Trigger $_ }) -join ', '
        if (-not $triggers) { $triggers = 'no trigger' }
        Add-Line ("  [{0}] {1}{2}" -f $task.State, $task.TaskPath, $task.TaskName)
        Add-Line ("      when: {0}; runs as: {1}" -f $triggers, $task.Principal.UserId)
        foreach ($action in $task.Actions) {
            if ($action.Execute) {
                Add-Line ("      runs: {0} {1}" -f $action.Execute, $action.Arguments)
            }
        }
        if ($info) {
            $last = if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $info.LastRunTime.ToString('yyyy-MM-dd HH:mm') } else { 'never' }
            Add-Line ("      last run: {0}, result 0x{1:X}" -f $last, $info.LastTaskResult)
        }
    }
}

# --- 3. Services -----------------------------------------------------------
Add-Line
Add-Line '== 3. Services that start automatically, program outside C:\Windows'
$windir = $env:SystemRoot.TrimEnd('\')
$services = @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue | Where-Object {
        $_.StartMode -eq 'Auto' -and $_.PathName -and
        ($_.PathName.Trim('"') -notlike "$windir\*")
    })
if ($services.Count -eq 0) {
    Add-Line '  none'
} else {
    foreach ($svc in ($services | Sort-Object DisplayName)) {
        Add-Line ("  [{0}] {1} ({2})" -f $svc.State, $svc.DisplayName, $svc.Name)
        Add-Line ("      runs: {0}" -f $svc.PathName)
    }
}

# --- 4. WSL ----------------------------------------------------------------
Add-Line
Add-Line '== 4. WSL distributions'
$wslOut = & wsl.exe -l -v 2>&1
if ($LASTEXITCODE -ne 0 -and -not $wslOut) {
    Add-Line '  wsl.exe did not answer'
} else {
    foreach ($row in $wslOut) {
        $clean = ($row -replace "`0", '').TrimEnd()
        if ($clean) { Add-Line ("  {0}" -f $clean) }
    }
}

$lines | Out-File -LiteralPath $OutFile -Encoding UTF8
$lines | ForEach-Object { Write-Output $_ }
Write-Output ''
Write-Output ("Report saved to {0}" -f $OutFile)
