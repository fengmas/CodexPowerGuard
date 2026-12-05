[CmdletBinding()]
param(
    [string]$SmtpServer,
    [ValidateRange(1, 65535)]
    [int]$SmtpPort = 465,
    [Parameter(Mandatory)]
    [string]$From,
    [string[]]$To,
    [string]$SmtpUser,
    [bool]$EnableSsl = $true,
    [string]$CredentialTarget = 'CodexAutoShutdown.SMTP',
    [string]$ConfigPath = 'C:\ProgramData\CodexAutoShutdown\config.json',
    [Security.SecureString]$Password,
    [switch]$SkipTestEmail
)

$ErrorActionPreference = 'Stop'

if (-not $To) {
    $To = $From
}

if (-not $SmtpServer) {
    $domain = ($From -split '@')[-1].ToLowerInvariant()
    $provider = switch ($domain) {
        'qq.com' { @{ Server = 'smtp.qq.com'; Port = 465 } }
        'foxmail.com' { @{ Server = 'smtp.qq.com'; Port = 465 } }
        '163.com' { @{ Server = 'smtp.163.com'; Port = 465 } }
        '126.com' { @{ Server = 'smtp.126.com'; Port = 465 } }
        'gmail.com' { @{ Server = 'smtp.gmail.com'; Port = 587 } }
        'outlook.com' { @{ Server = 'smtp.office365.com'; Port = 587 } }
        'hotmail.com' { @{ Server = 'smtp.office365.com'; Port = 587 } }
        'live.com' { @{ Server = 'smtp.office365.com'; Port = 587 } }
        default { $null }
    }
    if (-not $provider) {
        throw "Cannot infer SMTP settings for $domain. Supply -SmtpServer and -SmtpPort."
    }
    $SmtpServer = $provider.Server
    $SmtpPort = $provider.Port
}

if (-not $SmtpUser) {
    $SmtpUser = $From
}

$emailModule = Join-Path $PSScriptRoot 'EmailNotification.ps1'
if (-not (Test-Path -LiteralPath $emailModule -PathType Leaf)) {
    throw "Missing EmailNotification.ps1 beside this script: $emailModule"
}
. $emailModule

$configDir = Split-Path -Parent $ConfigPath
[void](New-Item -ItemType Directory -Path $configDir -Force)

if (-not $Password) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = [System.Windows.Forms.Form]::new()
    $label = [System.Windows.Forms.Label]::new()
    $input = [System.Windows.Forms.TextBox]::new()
    $ok = [System.Windows.Forms.Button]::new()
    $cancel = [System.Windows.Forms.Button]::new()
    try {
        $dialog.Text = 'SMTP authorization code'
        $dialog.ClientSize = [System.Drawing.Size]::new(440, 132)
        $dialog.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $dialog.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $dialog.TopMost = $true
        $dialog.MaximizeBox = $false
        $dialog.MinimizeBox = $false

        $label.Text = "Authorization code for $From"
        $label.SetBounds(20, 16, 400, 24)

        $input.UseSystemPasswordChar = $true
        $input.SetBounds(20, 48, 400, 26)

        $ok.Text = 'Save and test'
        $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $ok.SetBounds(242, 88, 84, 30)

        $cancel.Text = 'Cancel'
        $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $cancel.SetBounds(336, 88, 84, 30)

        $dialog.AcceptButton = $ok
        $dialog.CancelButton = $cancel
        $dialog.Controls.AddRange([System.Windows.Forms.Control[]]@($label, $input, $ok, $cancel))
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
            throw 'SMTP authorization code entry was cancelled.'
        }
        $Password = [System.Security.SecureString]::new()
        foreach ($character in $input.Text.ToCharArray()) {
            $Password.AppendChar($character)
        }
        $input.Clear()
    }
    finally {
        $dialog.Dispose()
    }
}

$plainPassword = [System.Net.NetworkCredential]::new('', $Password).Password
try {
    [CodexAutoShutdown.CredentialStore]::WritePassword($CredentialTarget, $SmtpUser, $plainPassword)
    Save-MachineEmailPassword -Password $plainPassword

    Set-MachineSecretFileAcl -FilePath (Get-MachineDpapiFilePath)
}
finally {
    $plainPassword = $null
}

$config = [ordered]@{
    SmtpServer = $SmtpServer
    SmtpPort = $SmtpPort
    From = $From
    To = @($To)
    SmtpUser = $SmtpUser
    EnableSsl = $EnableSsl
    CredentialTarget = $CredentialTarget
    MachineSecretPath = (Get-MachineDpapiFilePath)
}
$config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

if (-not $SkipTestEmail) {
    $subject = 'Codex auto shutdown email test'
    $body = @"
This is a test message from the Windows evening auto-shutdown task.

Computer: $env:COMPUTERNAME
Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
"@
    Send-ShutdownNotification -Subject $subject -Body $body -ConfigPath $ConfigPath
    Write-Output 'Configuration saved and test email sent.'
}
else {
    Write-Output 'Configuration saved; test email skipped.'
}

Write-Output "Config: $ConfigPath"
