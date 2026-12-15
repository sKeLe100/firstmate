# fm-windows-restart-recovery.ps1 - make a Windows 11 host that runs Firstmate
# work come back by itself after Windows Update restarts it while nobody is at
# the keyboard. Windows 11 offers no reliable switch that stops update restarts
# for good, so this script makes the restart survivable instead of trying to
# forbid it. docs/windows-restart-recovery.md is the operator guide.
#
# Usage (Windows PowerShell 5.1 or later, on the Windows host itself):
#   .\fm-windows-restart-recovery.ps1 [Check]
#   .\fm-windows-restart-recovery.ps1 Apply [-DryRun] [options]
#   .\fm-windows-restart-recovery.ps1 Undo  [-DryRun] [options]
#
# Check is the default. It changes nothing, needs no administrator rights, and
# reports the Windows edition, the latest restart events, whether a restart is
# pending, the sign-in-after-update setting, Tailscale's unattended mode and
# service start type, the recovery task, and any active-hours policy.
#
# Apply needs an elevated PowerShell opened by the account that normally signs
# in on this host, and is idempotent. It:
#   1. Sets the documented policy value DisableAutomaticRestartSignOn = 0 under
#      HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System, so after
#      an update restart Windows signs the last user back in and locks the
#      screen (Winlogon automatic restart sign-on). The lock screen still
#      protects the session; the saved credentials are deleted after sign-in.
#      It only works when that user was signed in, not signed out, before the
#      restart. AutomaticRestartSignOnConfig is left alone.
#   2. Runs `tailscale set --unattended`, so Tailscale stays connected at the
#      sign-in screen and the host stays reachable over the tailnet even when
#      the automatic sign-in fails. Skip it with -SkipTailscale.
#   3. Registers the scheduled task -TaskName (default
#      Firstmate-Restart-Recovery) for -User, triggered at that user's sign-in
#      after -LogonDelaySeconds, running without elevation:
#        wsl.exe -d <Distro> --cd ~ --exec bash -lc "<WslCommand>"
#      An empty -WslCommand only starts the distribution, so its systemd
#      services come up. The command's output is appended to
#      ~/.cache/fm-restart-recovery.log inside the distribution.
#      On a Firstmate primary host pass
#        -WslCommand '~/firstmate/bin/fm-primary-herdr.sh normal --boot --no-attach'
#      which refuses to start a second primary when one is already live.
#   4. Only when both -ActiveHoursStart and -ActiveHoursEnd are given, sets the
#      documented policy values SetActiveHours = 1, ActiveHoursStart and
#      ActiveHoursEnd under HKLM\Software\Policies\Microsoft\Windows\WindowsUpdate
#      so automatic update restarts happen only outside that window.
#      Windows caps the window at 18 hours.
#
# Undo needs the same elevated PowerShell. It removes the task, removes the
# DisableAutomaticRestartSignOn value (Windows' default for a home PC is on),
# removes the three active-hours values, and runs
# `tailscale set --unattended=false` unless -SkipTailscale is given.
#
# -DryRun with Apply or Undo prints every change it would make and changes
# nothing. The script never restarts, signs out, or shuts down Windows, never
# stores a password, and never turns on plain automatic logon (AutoAdminLogon).
#
# Options:
#   -Distro NAME             WSL distribution (default: Ubuntu)
#   -WslCommand TEXT         command run in the distribution at sign-in
#                            (default: empty, start the distribution only);
#                            it may not contain a double quote
#   -User NAME               account whose sign-in triggers the task
#                            (default: the account running the script)
#   -TaskName NAME           scheduled task name
#                            (default: Firstmate-Restart-Recovery)
#   -LogonDelaySeconds N     wait after sign-in before running (default: 60)
#   -ActiveHoursStart H      0-23, needs -ActiveHoursEnd
#   -ActiveHoursEnd H        0-23, needs -ActiveHoursStart
#   -SkipTailscale           leave Tailscale settings untouched
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Check', 'Apply', 'Undo')]
    [string]$Mode = 'Check',

    [switch]$DryRun,

    [ValidateNotNullOrEmpty()]
    [string]$Distro = 'Ubuntu',

    [string]$WslCommand = '',

    [string]$User = '',

    [ValidateNotNullOrEmpty()]
    [string]$TaskName = 'Firstmate-Restart-Recovery',

    [ValidateRange(0, 3600)]
    [int]$LogonDelaySeconds = 60,

    [ValidateRange(-1, 23)]
    [int]$ActiveHoursStart = -1,

    [ValidateRange(-1, 23)]
    [int]$ActiveHoursEnd = -1,

    [switch]$SkipTailscale
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ArsoKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$ArsoValue = 'DisableAutomaticRestartSignOn'
$WuKey = 'HKLM:\Software\Policies\Microsoft\Windows\WindowsUpdate'
$ActiveHoursValues = @('SetActiveHours', 'ActiveHoursStart', 'ActiveHoursEnd')
$RebootRequiredKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Auto Update\RebootRequired'

function Write-Line([string]$Label, [string]$Text) {
    Write-Output ('{0,-26} {1}' -f ($Label + ':'), $Text)
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RegValue([string]$Key, [string]$Name) {
    try {
        $item = Get-ItemProperty -Path $Key -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch {
        return $null
    }
}

function Get-TailscaleExe {
    $candidate = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path $candidate) { return $candidate }
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-TailscaleUnattended([string]$Exe) {
    try {
        $raw = & $Exe debug prefs 2>$null | Out-String
        $prefs = $raw | ConvertFrom-Json
        if ($null -ne $prefs.PSObject.Properties['ForceDaemon']) {
            if ($prefs.ForceDaemon) { return 'on' } else { return 'off' }
        }
    } catch {
        # Fall through to unknown.
    }
    return 'unknown (open the Tailscale tray menu, Preferences, Run unattended)'
}

function Get-TaskArgument {
    if ($WslCommand -eq '') {
        return ('-d {0} --exec true' -f $Distro)
    }
    $inner = 'mkdir -p $HOME/.cache; { date; ' + $WslCommand + '; } >>$HOME/.cache/fm-restart-recovery.log 2>&1'
    return ('-d {0} --cd ~ --exec bash -lc "{1}"' -f $Distro, $inner)
}

function Invoke-Change([string]$Description, [scriptblock]$Action) {
    if ($DryRun) {
        Write-Output ('Would ' + $Description)
        return
    }
    & $Action
    Write-Output ('Done: ' + $Description)
}

function Show-Check {
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        Write-Line 'Windows' ('{0} (build {1})' -f $os.Caption, $os.BuildNumber)
        Write-Line 'Last boot' ([string]$os.LastBootUpTime)
    } catch {
        Write-Line 'Windows' 'unknown'
    }

    try {
        $events = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1074 } -MaxEvents 3 -ErrorAction Stop
        foreach ($e in $events) {
            $first = ($e.Message -split "`r?`n")[0]
            Write-Line 'Restart event' ('{0} {1}' -f $e.TimeCreated, $first)
        }
    } catch {
        Write-Line 'Restart event' 'none readable'
    }

    if (Test-Path $RebootRequiredKey) {
        Write-Line 'Update restart pending' 'yes'
    } else {
        Write-Line 'Update restart pending' 'no'
    }

    $arso = Get-RegValue $ArsoKey $ArsoValue
    if ($null -eq $arso) {
        Write-Line 'Sign in after update' 'policy not set (the Settings toggle decides)'
    } elseif ($arso -eq 0) {
        Write-Line 'Sign in after update' 'on by policy'
    } else {
        Write-Line 'Sign in after update' 'off by policy'
    }

    if (-not $SkipTailscale) {
        $ts = Get-TailscaleExe
        if ($null -eq $ts) {
            Write-Line 'Tailscale' 'not found'
        } else {
            Write-Line 'Tailscale unattended' (Get-TailscaleUnattended $ts)
            $svc = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
            if ($svc) {
                Write-Line 'Tailscale service' ('{0}, starts {1}' -f $svc.Status, $svc.StartType)
            }
        }
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        $action = $task.Actions | Select-Object -First 1
        Write-Line 'Recovery task' ('{0}: {1} {2}' -f $task.State, $action.Execute, $action.Arguments)
    } else {
        Write-Line 'Recovery task' 'not registered'
    }

    $set = Get-RegValue $WuKey 'SetActiveHours'
    if ($set -eq 1) {
        $start = Get-RegValue $WuKey 'ActiveHoursStart'
        $end = Get-RegValue $WuKey 'ActiveHoursEnd'
        Write-Line 'Active hours policy' ('{0}:00 to {1}:00' -f $start, $end)
    } else {
        Write-Line 'Active hours policy' 'not set (Settings decides)'
    }
}

function Assert-ActiveHours {
    $given = @($ActiveHoursStart, $ActiveHoursEnd | Where-Object { $_ -ge 0 }).Count
    if ($given -eq 0) { return $false }
    if ($given -ne 2) { throw 'Give both -ActiveHoursStart and -ActiveHoursEnd, or neither.' }
    $span = ($ActiveHoursEnd - $ActiveHoursStart + 24) % 24
    if ($span -lt 1 -or $span -gt 18) {
        throw ('Active hours must span 1 to 18 hours; {0}:00 to {1}:00 spans {2}.' -f $ActiveHoursStart, $ActiveHoursEnd, $span)
    }
    return $true
}

if ($Mode -eq 'Check') {
    Show-Check
    exit 0
}

if ($WslCommand.Contains('"')) {
    throw '-WslCommand may not contain a double quote.'
}
$setActiveHours = Assert-ActiveHours
if ($User -eq '') {
    $User = [Security.Principal.WindowsIdentity]::GetCurrent().Name
}
if (-not $DryRun -and -not (Test-Admin)) {
    throw 'Apply and Undo need an elevated PowerShell (Run as administrator). Use -DryRun to preview without it.'
}

if ($Mode -eq 'Apply') {
    Invoke-Change "turn on sign in and lock after update restarts ($ArsoValue = 0)" {
        if (-not (Test-Path $ArsoKey)) { New-Item -Path $ArsoKey -Force | Out-Null }
        New-ItemProperty -Path $ArsoKey -Name $ArsoValue -PropertyType DWord -Value 0 -Force | Out-Null
    }

    if (-not $SkipTailscale) {
        $ts = Get-TailscaleExe
        if ($null -eq $ts) {
            Write-Output 'Skipped: Tailscale is not installed here.'
        } else {
            Invoke-Change 'keep Tailscale connected at the sign-in screen (tailscale set --unattended)' {
                & $ts set --unattended
                if ($LASTEXITCODE -ne 0) { throw "tailscale set --unattended exited $LASTEXITCODE" }
            }
        }
    }

    $argument = Get-TaskArgument
    Invoke-Change "register task '$TaskName' for $User at sign-in: wsl.exe $argument" {
        $action = New-ScheduledTaskAction -Execute 'wsl.exe' -Argument $argument
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $User
        $trigger.Delay = 'PT{0}S' -f $LogonDelaySeconds
        $principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Description 'Restart Firstmate work in WSL after Windows signs back in.' -Force | Out-Null
    }

    if ($setActiveHours) {
        Invoke-Change ("allow update restarts only outside {0}:00 to {1}:00" -f $ActiveHoursStart, $ActiveHoursEnd) {
            if (-not (Test-Path $WuKey)) { New-Item -Path $WuKey -Force | Out-Null }
            New-ItemProperty -Path $WuKey -Name 'SetActiveHours' -PropertyType DWord -Value 1 -Force | Out-Null
            New-ItemProperty -Path $WuKey -Name 'ActiveHoursStart' -PropertyType DWord -Value $ActiveHoursStart -Force | Out-Null
            New-ItemProperty -Path $WuKey -Name 'ActiveHoursEnd' -PropertyType DWord -Value $ActiveHoursEnd -Force | Out-Null
        }
    }
} else {
    Invoke-Change "remove task '$TaskName'" {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
    }
    Invoke-Change "remove the $ArsoValue policy value" {
        Remove-ItemProperty -Path $ArsoKey -Name $ArsoValue -ErrorAction SilentlyContinue
    }
    Invoke-Change 'remove the active-hours policy values' {
        foreach ($name in $ActiveHoursValues) {
            Remove-ItemProperty -Path $WuKey -Name $name -ErrorAction SilentlyContinue
        }
    }
    if (-not $SkipTailscale) {
        $ts = Get-TailscaleExe
        if ($null -ne $ts) {
            Invoke-Change 'turn off Tailscale unattended mode (tailscale set --unattended=false)' {
                & $ts set --unattended=false
                if ($LASTEXITCODE -ne 0) { throw "tailscale set --unattended=false exited $LASTEXITCODE" }
            }
        }
    }
}

if (-not $DryRun) {
    Write-Output ''
    Show-Check
}
