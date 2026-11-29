# Verification record

This record contains no account names, recipients, credentials, local profile
paths, or machine names. It documents the checks performed for the public
release.

## Automated checks

- `tests\Run-Tests.ps1` passed with zero failures across MIME and task checks.
- Every PowerShell script and module parsed without errors.
- The tests cover UTF-8 subject and body encoding, standard MIME framing,
  configuration validation, and scheduled-task XML requirements.
- `Install.ps1 -DryRun` completed with `ChangesMade: False`.
- The dry run accepted multiple recipients as a PowerShell string array.
- A scan of tracked files and Git history found no known email address,
  authorization code, or local profile path.

## Mail delivery

- A real SMTP test message was sent through the configured account.
- A Chinese subject and body were read back through IMAP and displayed
  correctly, confirming that the message is not double-encoded as Base64.
- Logs recorded the startup path as a successful non-test notification.

## Windows task checks

- The startup, wake, and idle-shutdown tasks all report `Ready`.
- The startup and wake tasks run as `SYSTEM` and do not require a desktop
  login.
- The idle-shutdown check runs in the interactive user session and supports a
  cancellable countdown.
- Test mode exercised the shutdown decision without invoking `shutdown.exe`.

## Notes

- Windows Fast Startup may skip the normal startup trigger. Use a full restart
  when validating boot notification behavior.
- Real configuration, DPAPI-protected credentials, runtime state, and logs stay
  under the local installation root and are excluded from Git.
