[CmdletBinding()]
param(
    [string]$SmtpUser,
    [string]$SmtpFrom,
    [string[]]$Recipients = @(),
    [string]$CredentialFile,
    [string]$Root = (Join-Path $env:ProgramData 'PowerGuard'),
    [string]$StartTime = '02:00',
    [string]$EndTime = '07:00',
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 60,
    [ValidateRange(10, 600)]
    [int]$CountdownSeconds = 120,
    [switch]$SkipEmailTest,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force

if ($DryRun) {
    $selectedSmtp = if ($SmtpUser) { $SmtpUser } else { '<SMTP account>' }
    $selectedRecipients = if ($Recipients.Count -gt 0) { $Recipients -join ', ' } else { $selectedSmtp }
    [pscustomobject]@{
        Mode             = 'DryRun'
        Root             = $Root
        SmtpUser         = $selectedSmtp
        Recipients       = $selectedRecipients
        CredentialSource = if ($CredentialFile) { 'file' } else { 'secure prompt' }
        Tasks            = 'would register startup, wake, and idle-shutdown tasks'
        ChangesMade      = $false
    } | Format-List
    exit 0
}

Install-PowerGuard `
    -Root $Root `
    -SmtpUser $SmtpUser `
    -SmtpFrom $(if ($SmtpFrom) { $SmtpFrom } else { $SmtpUser }) `
    -Recipients $Recipients `
    -CredentialFile $CredentialFile `
    -StartTime $StartTime `
    -EndTime $EndTime `
    -IdleMinutes $IdleMinutes `
    -CountdownSeconds $CountdownSeconds `
    -SkipEmailTest:$SkipEmailTest | Format-List
