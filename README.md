# CodexPowerGuard

PowerGuard is a small Windows power-notification and idle-shutdown setup. It
sends email without requiring a desktop login and keeps your SMTP credential
out of the repository.

CodexPowerGuard combines three scheduled tasks:

- `Codex-PowerGuard-StartupNotify` runs as `SYSTEM` at boot and emails a boot
  report without requiring a desktop login.
- `Codex-PowerGuard-IdleShutdown` runs in the logged-on user's session every five
  minutes during the configured window. It emails a pre-shutdown report, shows a
  cancellable countdown, then requests a normal Windows shutdown.
- `Codex-PowerGuard-WakeNotify` runs as `SYSTEM` after sleep or hibernate wake
  events, so closing and reopening a laptop lid also produces a notification.

The SMTP password is encrypted with machine-level DPAPI. The installation root
allows access only to `SYSTEM` and local Administrators.

## Install

The simplest path is an interactive prompt. Open an elevated Windows PowerShell
window in this directory and run:

```powershell
.\Configure.ps1
```

It asks for the SMTP account, a separate recipient (optional), and the password
or provider authorization code. The password is read as a secure string, encrypted
with machine-level DPAPI, and never printed. The installer sends one test email
and installs all three tasks.

For scripted installation, pass `-SmtpUser` and `-CredentialFile`. The credential
file must contain only the SMTP password or provider authorization code. Never
commit that file.

Preview configuration without changing the machine:

```powershell
.\Install.ps1 -DryRun
```

## Check

```powershell
.\Test-PowerGuard.ps1
.\Get-Status.ps1
```

Test the prompt and shutdown decision without shutting down:

```powershell
& 'C:\ProgramData\CodexPowerGuard\scripts\IdleShutdown.ps1' -TestMode -SimulateEligible
```

For an automated UI check, add `-CountdownSecondsOverride 6`; test mode skips
input cancellation and still never invokes `shutdown.exe`.

Test the boot notification path without waiting for a reboot:

```powershell
& 'C:\ProgramData\CodexPowerGuard\scripts\StartupNotify.ps1' -TestMode
```

## Uninstall

```powershell
.\Uninstall.ps1
```

Use `-KeepData` to retain configuration, logs, and state.
