# Public release checklist

- No real email address, SMTP password, authorization code, hostname, or local
  Windows profile path is stored in tracked files.
- The first-run path is `Configure.ps1` in an elevated PowerShell window.
- `Install.ps1 -DryRun` is repeatable and reports `ChangesMade: False`.
- `Test-PowerGuard.ps1` validates the machine-level configuration after install.
- The default installation root is `C:\ProgramData\PowerGuard`, and scheduled
  tasks use the `PowerGuard-*` prefix.
- Automated checks cover MIME framing, UTF-8 subject/body encoding, config
  validation, and task XML requirements.
- SMTP credentials use machine-level DPAPI and the installation root is restricted
  to `SYSTEM` and local Administrators.
