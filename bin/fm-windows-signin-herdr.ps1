# fm-windows-signin-herdr.ps1 - open a visible PowerShell window at Windows
# sign-in that starts WSL, changes to the Firstmate folder and runs herdr, so
# the previous Herdr session comes back on screen. Nothing else: it does not
# call bin/fm-primary-herdr.sh, so it never stops on that launcher's
# duplicate-startup refusals. docs/windows-restart-recovery.md is the guide.
#
# Usage (Windows PowerShell 5.1 or later, as the account that signs in; no
# administrator rights needed):
#   .\fm-windows-signin-herdr.ps1 [Check]
#   .\fm-windows-signin-herdr.ps1 Install [-DryRun] [options]
#   .\fm-windows-signin-herdr.ps1 Remove  [-DryRun] [options]
#
# Check is the default and changes nothing. It shows whether this script's
# shortcut is installed, then lists every other Startup-folder item and every
# scheduled task that mentions wsl, herdr or firstmate, so an older start
# script can be found and removed by hand.
#
# Install puts one shortcut, "<Name>.lnk", in this account's Startup folder.
# At sign-in, including the automatic sign-in Windows does after an update
# restart, it opens:
#   powershell.exe -NoExit -Command wsl.exe -d <Distro> --exec bash -lic 'cd <Folder> && exec herdr'
# -NoExit keeps the window open after herdr ends, so an error stays readable.
# Running Install again replaces the shortcut. Remove deletes only that
# shortcut. Neither touches any other startup item or task.
#
# Options:
#   -Distro NAME    WSL distribution (default: Ubuntu)
#   -Folder PATH    folder inside WSL to start herdr in (default: ~/firstmate)
#   -Name NAME      shortcut name (default: Firstmate herdr)
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Check', 'Install', 'Remove')]
    [string]$Mode = 'Check',

    [switch]$DryRun,

    [ValidateNotNullOrEmpty()]
    [string]$Distro = 'Ubuntu',

    [ValidateNotNullOrEmpty()]
    [string]$Folder = '~/firstmate',

    [ValidateNotNullOrEmpty()]
    [string]$Name = 'Firstmate herdr'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($Folder -match "['""]") { throw '-Folder may not contain a quote' }
if ($Distro -match "['""\s]") { throw '-Distro may not contain a quote or a space' }

$StartupDir = [Environment]::GetFolderPath('Startup')
$ShortcutPath = Join-Path $StartupDir ($Name + '.lnk')
$PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$Arguments = "-NoExit -Command wsl.exe -d $Distro --exec bash -lic 'cd $Folder && exec herdr'"

function Write-Line([string]$Label, [string]$Text) {
    Write-Output ('{0,-22} {1}' -f ($Label + ':'), $Text)
}

function Get-ShortcutCommand([string]$Path) {
    try {
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($Path)
        return ($link.TargetPath + ' ' + $link.Arguments).Trim()
    } catch {
        return '(could not read)'
    }
}

function Show-Check {
    Write-Line 'Startup folder' $StartupDir
    if (Test-Path $ShortcutPath) {
        Write-Line 'This shortcut' ('installed: ' + (Get-ShortcutCommand $ShortcutPath))
    } else {
        Write-Line 'This shortcut' 'not installed'
    }

    $pattern = 'wsl|herdr|firstmate'
    $found = 0
    $folders = @($StartupDir, [Environment]::GetFolderPath('CommonStartup'))
    foreach ($dir in $folders) {
        if (-not (Test-Path $dir)) { continue }
        foreach ($item in Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue) {
            if ($item.FullName -eq $ShortcutPath) { continue }
            $text = $item.Name
            if ($item.Extension -eq '.lnk') {
                $text = $text + ' -> ' + (Get-ShortcutCommand $item.FullName)
            } elseif ($item.Length -lt 65536) {
                $text = $text + ' ' + ((Get-Content -Path $item.FullName -Raw -ErrorAction SilentlyContinue) -replace '\s+', ' ')
            }
            if ($text -match $pattern) {
                Write-Line 'Other startup item' $item.FullName
                $found++
            }
        }
    }

    try {
        foreach ($task in Get-ScheduledTask -ErrorAction Stop) {
            $actions = ($task.Actions | ForEach-Object {
                if ($_.PSObject.Properties['Execute']) { $_.Execute + ' ' + $_.Arguments }
            }) -join '; '
            if (($task.TaskName + ' ' + $actions) -match $pattern) {
                Write-Line 'Scheduled task' ($task.TaskPath + $task.TaskName + ' [' + $task.State + ']: ' + $actions.Trim())
                $found++
            }
        }
    } catch {
        Write-Line 'Scheduled tasks' 'could not be listed'
    }

    if ($found -eq 0) { Write-Line 'Other starters' 'none found' }
}

switch ($Mode) {
    'Check' {
        Show-Check
    }
    'Install' {
        Write-Line 'Shortcut' $ShortcutPath
        Write-Line 'Runs' ($PowerShellExe + ' ' + $Arguments)
        if ($DryRun) {
            Write-Line 'Dry run' 'nothing changed'
            break
        }
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($ShortcutPath)
        $link.TargetPath = $PowerShellExe
        $link.Arguments = $Arguments
        $link.WorkingDirectory = $env:USERPROFILE
        $link.Description = 'Start WSL and bring back the Herdr session'
        $link.Save()
        Write-Line 'Installed' 'the window opens at the next sign-in'
        Show-Check
    }
    'Remove' {
        if (-not (Test-Path $ShortcutPath)) {
            Write-Line 'Shortcut' 'not installed, nothing to remove'
            break
        }
        if ($DryRun) {
            Write-Line 'Would remove' $ShortcutPath
            break
        }
        Remove-Item -Path $ShortcutPath
        Write-Line 'Removed' $ShortcutPath
    }
}
