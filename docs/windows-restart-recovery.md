# Coming back after a Windows update restart

A Windows 11 host that runs Firstmate work in WSL can be restarted by Windows Update while nobody is at the keyboard.
After that restart the PC waits at the sign-in screen, so WSL, the Herdr session, the primary, and anything started from a sign-in never come back, and with Tailscale in its default mode the host also drops off the tailnet.
This guide makes that restart survivable on each host with one script, [`bin/fm-windows-restart-recovery.ps1`](../bin/fm-windows-restart-recovery.ps1), whose header owns the exact settings, options, and undo behavior.

## Why not just block the restart

Windows 11 has no dependable setting that stops update restarts for good.
Active hours only move the restart outside a window of at most 18 hours.
The older "No auto-restart with logged on users" policy does not apply to Windows 11 the way it reads, and Microsoft warns it can stop quality updates from ever finishing.
The "Notify me when a restart is required" toggle in Settings only holds the restart for 24 hours after its first notice.
Pausing updates in Settings works for a short stretch, but updates resume and install when the pause ends.
Sources: Microsoft's [Manage device restarts after updates](https://learn.microsoft.com/windows/deployment/update/waas-restart) and [Use Group Policy to configure Windows Update client policies](https://learn.microsoft.com/windows/deployment/update/waas-wufb-group-policy).

## What the script sets up

- **Sign in after update:** Windows signs the last user back in after an update restart and locks the screen at once, so programs that start at sign-in run while the screen stays locked ([Winlogon automatic restart sign-on](https://learn.microsoft.com/windows-server/identity/ad-ds/manage/component-updates/winlogon-automatic-restart-sign-on--arso-)).
- **Tailscale at the sign-in screen:** Tailscale's [Run unattended](https://tailscale.com/kb/1088/run-unattended) mode keeps the host on the tailnet before anyone signs in, so SSH still works if the automatic sign-in fails.
- **Recovery task:** a scheduled task starts WSL at sign-in and, when given a command, runs it there, such as the primary's boot recovery from [Herdr backend](herdr-backend.md).
- **Optional active hours:** a restart window, only when both hours are passed.

It never stores a password and never turns on plain automatic logon, which would leave the desktop open to anyone at the keyboard.

## Trade-offs

Sign in after update only works when the user was signed in, not signed out, before the restart.
It does not run when Windows asks for a password change, when the account is disabled, or when sign-in hours block it.
On a home PC Microsoft does not require drive encryption for it, but it does keep sign-in material on disk until the sign-in, so it suits a machine in a secure place at home and not a portable one.
Run unattended means the tailnet stays up for whoever turned it on, and Tailscale's node key still expires on its usual schedule unless key expiry is turned off for that machine in the Tailscale admin console.

## Steps for each host

Run these in Windows PowerShell on the host itself, from a folder that holds the script.

1. Look first, with no changes: `.\fm-windows-restart-recovery.ps1 Check`.
2. Preview the changes: `.\fm-windows-restart-recovery.ps1 Apply -DryRun` plus the host's options below.
3. Open PowerShell with Run as administrator and run the same line without `-DryRun`.
4. Test it: sign in normally, then run `shutdown /g /t 0`, which restarts and uses the same sign-in path as an update restart on a home PC.
5. After the restart, check that the PC shows the lock screen rather than the sign-in screen, that the host answers over Tailscale, and that the work in WSL came back.

On a Firstmate primary host such as PC01, pass the primary's boot recovery as the command:

```powershell
.\fm-windows-restart-recovery.ps1 Apply -WslCommand '~/firstmate/bin/fm-primary-herdr.sh normal --boot --no-attach'
```

On a worker host such as PC02, starting WSL is enough, because its services and scheduled tasks already start on their own:

```powershell
.\fm-windows-restart-recovery.ps1 Apply
```

To remove everything the script set, run `.\fm-windows-restart-recovery.ps1 Undo` in an elevated PowerShell.
