Set-StrictMode -Version Latest

$script:ModuleRoot = $PSScriptRoot
$script:LastInputTypeName = 'PowerGuard.LastInputProbe'
$script:ConsoleWindowTypeName = 'PowerGuard.ConsoleWindow'
$script:LegacySecretEntropy = 'CodexPowerGuard SMTP credential v1'
$script:SecretEntropy = 'PowerGuard SMTP credential v1'
$script:TaskNames = @(
    'PowerGuard-StartupNotify'
    'PowerGuard-WakeNotify'
    'PowerGuard-IdleShutdown'
)
$script:LegacyTaskNames = @(
    'Codex-PowerGuard-StartupNotify'
    'Codex-PowerGuard-WakeNotify'
    'Codex-PowerGuard-IdleShutdown'
)

function Get-PowerGuardTaskNames {
    return @($script:TaskNames)
}

function Get-PowerGuardLegacyTaskNames {
    return @($script:LegacyTaskNames)
}

function Remove-PowerGuardScheduledTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName
    )

    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $folder = $service.GetFolder('\')
    try {
        [void]$folder.GetTask($TaskName)
    }
    catch {
        return $false
    }
    try {
        $folder.DeleteTask($TaskName, 0)
    }
    catch {
        throw "Failed to remove scheduled task $TaskName`: $($_.Exception.Message)"
    }
    return $true
}

function Test-PowerGuardScheduledTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName
    )

    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    try {
        [void]$service.GetFolder('\').GetTask($TaskName)
        return $true
    }
    catch {
        return $false
    }
}

function Remove-PowerGuardLegacyTasks {
    [CmdletBinding()]
    param()

    $removed = foreach ($taskName in $script:LegacyTaskNames) {
        if (Remove-PowerGuardScheduledTask -TaskName $taskName) {
            $taskName
        }
    }
    return @($removed)
}

function Get-PowerGuardPaths {
    [CmdletBinding()]
    param(
        [string]$Root = 'C:\ProgramData\PowerGuard'
    )

    [pscustomobject]@{
        Root         = $Root
        Config       = Join-Path $Root 'config.json'
        Secret       = Join-Path $Root 'secrets\smtp.json'
        RuntimeState = Join-Path $Root 'state\boot-record.json'
        Log          = Join-Path $Root 'logs\powerguard.log'
        Scripts      = Join-Path $Root 'scripts'
    }
}

function Get-PowerGuardTaskSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName
    )

    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($TaskName)
    $state = switch ([int]$task.State) {
        1 { 'Disabled' }
        2 { 'Queued' }
        3 { 'Ready' }
        4 { 'Running' }
        default { "Unknown($($task.State))" }
    }
    return [pscustomobject]@{
        TaskName = $task.Name
        State    = $state
        Xml      = [string]$task.Xml
        LastRunTime = $task.LastRunTime
        LastResult  = $task.LastTaskResult
        NextRunTime = $task.NextRunTime
    }
}

function Initialize-PowerGuardState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [switch]$SkipLogRotation
    )

    foreach ($directory in @($Paths.Root, (Split-Path $Paths.Secret), (Split-Path $Paths.RuntimeState), (Split-Path $Paths.Log), $Paths.Scripts)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }

    if ($SkipLogRotation) {
        return
    }

    $log = Get-Item -LiteralPath $Paths.Log -ErrorAction SilentlyContinue
    if ($log -and $log.Length -ge 2MB) {
        $archive = Join-Path (Split-Path $Paths.Log) ('powerguard-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Move-Item -LiteralPath $Paths.Log -Destination $archive
    }
}

function Write-PowerGuardLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    Initialize-PowerGuardState -Paths $Paths
    $line = '{0} [{1}] [pid {2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $PID, $Message
    Add-Content -LiteralPath $Paths.Log -Value $line -Encoding UTF8
}

function Hide-PowerGuardConsole {
    [CmdletBinding()]
    param()

    if (-not ($script:ConsoleWindowTypeName -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace PowerGuard
{
    public static class ConsoleWindow
    {
        [DllImport("kernel32.dll")]
        private static extern IntPtr GetConsoleWindow();

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        public static void Hide()
        {
            IntPtr handle = GetConsoleWindow();
            if (handle != IntPtr.Zero)
            {
                ShowWindow(handle, 0);
            }
        }
    }
}
'@
    }

    [PowerGuard.ConsoleWindow]::Hide()
}

function Get-PowerGuardIdleSeconds {
    [CmdletBinding()]
    param()

    if (-not ($script:LastInputTypeName -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace PowerGuard
{
    public static class LastInputProbe
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        public static uint GetIdleSeconds()
        {
            LASTINPUTINFO info = new LASTINPUTINFO();
            info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref info))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }

            uint now = unchecked((uint)Environment.TickCount);
            return unchecked(now - info.dwTime);
        }
    }
}
'@
    }

    return [PowerGuard.LastInputProbe]::GetIdleSeconds()
}

function ConvertTo-PowerGuardClockTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Value,
        [Parameter(Mandatory)]
        [string]$Name
    )

    $parsed = [datetime]::MinValue
    $formats = [string[]]@('H:mm', 'HH:mm')
    if (-not [datetime]::TryParseExact($Value, $formats, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        throw "$Name must use HH:mm format, for example 02:00."
    }
    return $parsed.TimeOfDay
}

function Test-PowerGuardTimeWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [TimeSpan]$Now,
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$End
    )

    if ($Start -eq $End) {
        return $true
    }
    if ($Start -lt $End) {
        return $Now -ge $Start -and $Now -lt $End
    }
    return $Now -ge $Start -or $Now -lt $End
}

function Protect-PowerGuardSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [string]$UserName,
        [Parameter(Mandatory)]
        [string]$Password
    )

    if ([string]::IsNullOrWhiteSpace($UserName) -or [string]::IsNullOrWhiteSpace($Password)) {
        throw 'SMTP username and password must not be empty.'
    }

    Add-Type -AssemblyName System.Security
    $plain = [Text.Encoding]::UTF8.GetBytes($Password)
    try {
        $cipher = [Security.Cryptography.ProtectedData]::Protect(
            $plain,
            [Text.Encoding]::UTF8.GetBytes($script:SecretEntropy),
            [Security.Cryptography.DataProtectionScope]::LocalMachine
        )
    }
    finally {
        [Array]::Clear($plain, 0, $plain.Length)
    }

    $secret = [ordered]@{
        Version    = 1
        UserName   = $UserName
        CipherText = [Convert]::ToBase64String($cipher)
    }
    $json = $secret | ConvertTo-Json
    Set-Content -LiteralPath $Paths.Secret -Value $json -Encoding UTF8

    & "$env:SystemRoot\System32\icacls.exe" $Paths.Secret /inheritance:r `
        /grant:r 'SYSTEM:(F)' 'Administrators:(F)' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls failed while locking down $($Paths.Secret)."
    }

    return [pscustomobject]@{
        Path = $Paths.Secret
        UserName = $UserName
        EncryptedLength = $cipher.Length
    }
}

function Unprotect-PowerGuardSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths
    )

    if (-not (Test-Path -LiteralPath $Paths.Secret -PathType Leaf)) {
        throw "SMTP secret file not found: $($Paths.Secret)"
    }

    Add-Type -AssemblyName System.Security
    $secret = Get-Content -LiteralPath $Paths.Secret -Raw | ConvertFrom-Json
    if ([int]$secret.Version -ne 1 -or [string]::IsNullOrWhiteSpace($secret.CipherText)) {
        throw "Unsupported SMTP secret format in $($Paths.Secret)."
    }

    $cipher = [Convert]::FromBase64String($secret.CipherText)
    $plain = $null
    $entropyCandidates = @($script:SecretEntropy, $script:LegacySecretEntropy) | Select-Object -Unique
    $lastError = $null
    foreach ($entropy in $entropyCandidates) {
        try {
            $plain = [Security.Cryptography.ProtectedData]::Unprotect(
                $cipher,
                [Text.Encoding]::UTF8.GetBytes($entropy),
                [Security.Cryptography.DataProtectionScope]::LocalMachine
            )
            break
        }
        catch {
            $lastError = $_
        }
    }
    if ($null -eq $plain) {
        throw "Unable to decrypt the SMTP secret with the current or legacy PowerGuard key: $($lastError.Exception.Message)"
    }
    try {
        return [pscustomobject]@{
            UserName = [string]$secret.UserName
            Password = [Text.Encoding]::UTF8.GetString($plain)
        }
    }
    finally {
        [Array]::Clear($plain, 0, $plain.Length)
    }
}

function Get-PowerGuardConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths
    )

    if (-not (Test-Path -LiteralPath $Paths.Config -PathType Leaf)) {
        throw "Configuration file not found: $($Paths.Config)"
    }

    $config = Get-Content -LiteralPath $Paths.Config -Raw | ConvertFrom-Json
    $required = @('Smtp', 'Recipients', 'Shutdown')
    foreach ($name in $required) {
        if ($null -eq $config.$name) {
            throw "Configuration is missing '$name': $($Paths.Config)"
        }
    }
    if ($config.Smtp.Port -ne 465) {
        throw "Only implicit TLS on SMTP port 465 is supported; configured port is $($config.Smtp.Port)."
    }
    if ([string]::IsNullOrWhiteSpace([string]$config.Smtp.Host)) {
        throw 'Configuration Smtp.Host is empty.'
    }
    if (@($config.Recipients).Count -eq 0) {
        throw 'Configuration Recipients is empty.'
    }

    return $config
}

function Get-PowerGuardPublicIp {
    [CmdletBinding()]
    param(
        [int]$TimeoutSeconds = 4
    )

    $endpoints = @(
        'https://api.ipify.org'
        'https://ifconfig.me/ip'
        'https://ipinfo.io/ip'
    )
    foreach ($endpoint in $endpoints) {
        try {
            $value = Invoke-RestMethod -Uri $endpoint -TimeoutSec $TimeoutSeconds -UseBasicParsing
            $ip = [ipaddress]::Any
            if ([ipaddress]::TryParse(([string]$value).Trim(), [ref]$ip)) {
                return $ip.ToString()
            }
        }
        catch {
            continue
        }
    }
    return $null
}

function Get-PowerGuardLocalAddresses {
    [CmdletBinding()]
    param()

    $addresses = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -ne '127.0.0.1' -and
            $_.AddressState -eq 'Preferred' -and
            $_.PrefixOrigin -ne 'WellKnown'
        } |
        Select-Object -ExpandProperty IPAddress

    if ($addresses) {
        return @($addresses)
    }
    return @()
}

function ConvertTo-PowerGuardCurlQuoted {
    param(
        [Parameter(Mandatory)]
        [string]$Value
    )

    return '"{0}"' -f (($Value -replace '\\', '\\\\') -replace '"', '\"')
}

function Format-PowerGuardMimeMessage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$From,
        [Parameter(Mandatory)]
        [string]$To,
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$BodyText,
        [Parameter(Mandatory)]
        [string]$MessageId,
        [string]$Tag = 'mail'
    )

    $utf8 = [Text.UTF8Encoding]::new($false)
    $subjectLine = '=?UTF-8?B?{0}?=' -f [Convert]::ToBase64String($utf8.GetBytes($Subject))
    $dateLine = (Get-Date).ToString('ddd, dd MMM yyyy HH:mm:ss zzz', [cultureinfo]::InvariantCulture)
    $bodyBase64 = [Convert]::ToBase64String($utf8.GetBytes($BodyText))
    $wireBodyLines = @()
    for ($offset = 0; $offset -lt $bodyBase64.Length; $offset += 76) {
        $wireBodyLines += $bodyBase64.Substring($offset, [math]::Min(76, $bodyBase64.Length - $offset))
    }
    $wireLines = @(
        "From: $From"
        "To: $To"
        "Subject: $subjectLine"
        "Date: $dateLine"
        "Message-ID: $MessageId"
        'MIME-Version: 1.0'
        'Content-Type: text/plain; charset=UTF-8'
        'Content-Transfer-Encoding: base64'
        "X-PowerGuard: $Tag"
        ''
    ) + $wireBodyLines
    return ($wireLines -join "`r`n") + "`r`n"
}

function Send-PowerGuardMail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [pscustomobject]$Config,
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$BodyText,
        [string]$Tag = 'mail'
    )

    $credential = Unprotect-PowerGuardSecret -Paths $Paths
    $messageId = '<{0}@{1}>' -f ([guid]::NewGuid().ToString('N')), $Config.Smtp.Host
    $from = [string]$Config.Smtp.From
    $to = (@($Config.Recipients) | ForEach-Object { [string]$_ }) -join ', '
    if ([string]::IsNullOrWhiteSpace($from)) {
        throw 'Configuration Smtp.From is empty.'
    }
    if ([string]::IsNullOrWhiteSpace($to)) {
        throw 'Configuration Recipients is empty.'
    }

    $wirePayload = Format-PowerGuardMimeMessage -From $from -To $to -Subject $Subject -BodyText $BodyText -MessageId $messageId -Tag $Tag
    $bodyPath = Join-Path $env:TEMP ('powerguard-{0}-{1}.eml' -f $Tag, [guid]::NewGuid().ToString('N'))
    $configLines = @(
        'url = {0}' -f (ConvertTo-PowerGuardCurlQuoted ("smtps://{0}:{1}" -f $Config.Smtp.Host, $Config.Smtp.Port))
        'mail-from = {0}' -f (ConvertTo-PowerGuardCurlQuoted $from)
    )
    foreach ($recipient in @($Config.Recipients)) {
        $configLines += 'mail-rcpt = {0}' -f (ConvertTo-PowerGuardCurlQuoted ([string]$recipient))
    }
    $configLines += @(
        'user = {0}' -f (ConvertTo-PowerGuardCurlQuoted ('{0}:{1}' -f $credential.UserName, $credential.Password))
        'upload-file = {0}' -f (ConvertTo-PowerGuardCurlQuoted $bodyPath)
        'silent'
        'ssl-reqd'
        'connect-timeout = 20'
        'max-time = 45'
    )

    try {
        # The file is the complete MIME message; curl must not encode it a second time.
        [IO.File]::WriteAllText($bodyPath, $wirePayload, [Text.UTF8Encoding]::new($false))
        $curlOutput = $configLines | & "$env:SystemRoot\System32\curl.exe" --config - 2>&1
        $curlExit = $LASTEXITCODE
        if ($curlExit -ne 0) {
            $detail = ($curlOutput | Out-String).Trim()
            throw "curl SMTP send failed (exit $curlExit): $detail"
        }
    }
    finally {
        Remove-Item -LiteralPath $bodyPath -Force -ErrorAction SilentlyContinue
    }

    return $messageId
}

function Send-PowerGuardMailWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [pscustomobject]$Config,
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$BodyText,
        [string]$Tag = 'mail',
        [int]$Attempts = 4
    )

    $lastError = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            $messageId = Send-PowerGuardMail -Paths $Paths -Config $Config -Subject $Subject -BodyText $BodyText -Tag $Tag
            Write-PowerGuardLog -Paths $Paths -Message "Mail sent; tag=$Tag; messageId=$messageId; attempt=$attempt."
            return $messageId
        }
        catch {
            $lastError = $_
            Write-PowerGuardLog -Paths $Paths -Level WARN -Message "Mail attempt $attempt/$Attempts failed; tag=$Tag; error=$($_.Exception.Message)"
            if ($attempt -lt $Attempts) {
                Start-Sleep -Seconds ([math]::Min(30, [math]::Pow(2, $attempt)))
            }
        }
    }

    throw "Mail delivery failed after $Attempts attempts: $($lastError.Exception.Message)"
}

function Send-PowerGuardMailBestEffort {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [pscustomobject]$Config,
        [Parameter(Mandatory)]
        [string]$Subject,
        [Parameter(Mandatory)]
        [string]$BodyText,
        [string]$Tag = 'mail',
        [int]$Attempts = 2
    )

    try {
        return Send-PowerGuardMailWithRetry -Paths $Paths -Config $Config -Subject $Subject -BodyText $BodyText -Tag $Tag -Attempts $Attempts
    }
    catch {
        Write-PowerGuardLog -Paths $Paths -Level ERROR -Message "Best-effort mail failed; tag=$Tag; error=$($_.Exception.Message)"
        return $null
    }
}

function Wait-PowerGuardNetwork {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Paths,
        [Parameter(Mandatory)]
        [pscustomobject]$Config,
        [int]$TimeoutSeconds = 90
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $client = [Net.Sockets.TcpClient]::new()
            try {
                $task = $client.ConnectAsync([string]$Config.Smtp.Host, [int]$Config.Smtp.Port)
                if ($task.Wait(5000) -and $client.Connected) {
                    Write-PowerGuardLog -Paths $Paths -Message "SMTP endpoint reachable: $($Config.Smtp.Host):$($Config.Smtp.Port)."
                    return $true
                }
            }
            finally {
                $client.Dispose()
            }
        }
        catch {
            Write-PowerGuardLog -Paths $Paths -Level WARN -Message "Network probe failed: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Show-PowerGuardShutdownPrompt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$Seconds,
        [Parameter(Mandatory)]
        [int]$IdleForMinutes,
        [switch]$IsTest,
        [switch]$IgnoreInput
    )

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = [System.Windows.Forms.Form]::new()
    $titleLabel = [System.Windows.Forms.Label]::new()
    $messageLabel = [System.Windows.Forms.Label]::new()
    $countdownLabel = [System.Windows.Forms.Label]::new()
    $cancelButton = [System.Windows.Forms.Button]::new()
    $timer = [System.Windows.Forms.Timer]::new()
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    $ignoreInputUntil = [DateTime]::UtcNow.AddSeconds(1)

    try {
        $form.Text = if ($IsTest) { '自动关机测试' } else { '自动关机提示' }
        $form.ClientSize = [System.Drawing.Size]::new(540, 235)
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.ShowInTaskbar = $true
        $form.TopMost = $true
        $form.BackColor = [System.Drawing.Color]::White
        $form.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 10)

        $titleLabel.Text = if ($IsTest) { '自动关机设置测试' } else { '电脑即将自动关机' }
        $titleLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 18, [System.Drawing.FontStyle]::Bold)
        $titleLabel.ForeColor = [System.Drawing.Color]::FromArgb(32, 32, 32)
        $titleLabel.SetBounds(28, 22, 484, 38)

        $messageLabel.Text = "已经连续 {0} 分钟没有键盘或鼠标操作。`r`n`r`n需要继续使用电脑，请点击下方按钮取消本次关机。" -f $IdleForMinutes
        $messageLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 11)
        $messageLabel.ForeColor = [System.Drawing.Color]::FromArgb(64, 64, 64)
        $messageLabel.SetBounds(30, 72, 480, 72)

        $countdownLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
        $countdownLabel.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40)
        $countdownLabel.SetBounds(30, 151, 285, 32)

        $cancelButton.Text = '取消关机'
        $cancelButton.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
        $cancelButton.SetBounds(382, 170, 128, 40)
        $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $cancelButton.FlatStyle = [System.Windows.Forms.FlatStyle]::System

        $form.AcceptButton = $cancelButton
        $form.CancelButton = $cancelButton
        $form.Controls.AddRange([System.Windows.Forms.Control[]]@(
                $titleLabel
                $messageLabel
                $countdownLabel
                $cancelButton
            ))

        $countdownLabel.Text = "剩余 {0} 秒后关机" -f $Seconds

        $timer.Interval = 1000
        $timer.Add_Tick({
                try {
                    $remaining = [int][math]::Ceiling(($deadline - [DateTime]::UtcNow).TotalSeconds)
                    if ($remaining -le 0) {
                        $timer.Stop()
                        $form.Tag = 'countdown'
                        $form.Close()
                        return
                    }

                    $countdownLabel.Text = "剩余 {0} 秒后关机" -f $remaining
                    if (-not $IgnoreInput -and [DateTime]::UtcNow -ge $ignoreInputUntil -and (Get-PowerGuardIdleSeconds) -lt 2) {
                        $timer.Stop()
                        $form.Tag = 'input'
                        $form.Close()
                    }
                }
                catch {
                    $timer.Stop()
                    $form.Tag = 'error'
                    $form.Close()
                }
            }.GetNewClosure())

        $timer.Start()
        [void]$form.ShowDialog()
        $timer.Stop()

        if ($form.Tag -eq 'countdown') {
            return 'shutdown'
        }
        if ($form.Tag -eq 'input') {
            return 'input'
        }
        if ($form.Tag -eq 'error') {
            return 'error'
        }
        return 'cancelled'
    }
    finally {
        $timer.Dispose()
        $form.Dispose()
    }
}

function Get-PowerGuardBootInfo {
    [CmdletBinding()]
    param()

    $os = Get-CimInstance Win32_OperatingSystem
    $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    $batteryText = if ($battery) {
        'Battery {0}%, status {1}' -f $battery.EstimatedChargeRemaining, $battery.BatteryStatus
    }
    else {
        'No battery reported'
    }

    return [pscustomobject]@{
        ComputerName = $env:COMPUTERNAME
        BootTime     = $os.LastBootUpTime
        Uptime       = (Get-Date) - $os.LastBootUpTime
        LocalAddresses = Get-PowerGuardLocalAddresses
        PublicAddress = Get-PowerGuardPublicIp
        Battery      = $batteryText
    }
}

function Get-PowerGuardShutdownReason {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [datetime]$BootTime
    )

    try {
        $events = Get-WinEvent -FilterHashtable @{
            LogName      = 'System'
            Id           = 1074, 6006, 6008, 41
            StartTime    = $BootTime.AddDays(-3)
        } -MaxEvents 20 -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{
            Kind = 'unknown'
            Text = "No shutdown event available: $($_.Exception.Message)"
        }
    }

    $previous = $events |
        Where-Object { $_.TimeCreated -lt $BootTime.AddSeconds(-5) } |
        Sort-Object TimeCreated -Descending |
        Select-Object -First 1
    if (-not $previous) {
        return [pscustomobject]@{ Kind = 'unknown'; Text = 'No event before this boot was found.' }
    }

    $message = ($previous.Message -replace '\s+', ' ').Trim()
    $kind = switch ($previous.Id) {
        41 { 'unexpected' }
        6008 { 'unexpected' }
        1074 { 'planned' }
        6006 { 'shutdown' }
        default { 'unknown' }
    }
    return [pscustomobject]@{
        Kind = $kind
        Text = "Event $($previous.Id) at $($previous.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')): $message"
    }
}

function Format-PowerGuardReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Info,
        [Parameter(Mandatory)]
        [pscustomobject]$ShutdownReason,
        [string]$Title = 'PowerGuard'
    )

    $local = if (@($Info.LocalAddresses).Count -gt 0) { @($Info.LocalAddresses) -join ', ' } else { 'unavailable' }
    $public = if ($Info.PublicAddress) { $Info.PublicAddress } else { 'unavailable' }
    $uptime = '{0}d {1:hh\:mm\:ss}' -f [int]$Info.Uptime.TotalDays, $Info.Uptime

    return @"
$Title

Computer : $($Info.ComputerName)
Boot time: $($Info.BootTime.ToString('yyyy-MM-dd HH:mm:ss zzz'))
Uptime   : $uptime
Local IP : $local
Public IP: $public
Power    : $($Info.Battery)

Previous shutdown
$($ShutdownReason.Text)
"@
}

function Format-PowerGuardTestBody {
    [CmdletBinding()]
    param()

    return @"
PowerGuard SMTP test

Computer: $env:COMPUTERNAME
Time    : $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))

This message confirms that the machine-level SMTP credential can send mail.
The startup notification task runs as SYSTEM and does not require a desktop login.
"@
}

function Get-PowerGuardLastWake {
    [CmdletBinding()]
    param()

    try {
        $event = Get-WinEvent -FilterHashtable @{
            LogName      = 'System'
            ProviderName = 'Microsoft-Windows-Power-Troubleshooter'
            Id           = 1
        } -MaxEvents 1 -ErrorAction Stop
        return [pscustomobject]@{
            Time    = $event.TimeCreated
            Summary = ($event.Message -replace '\s+', ' ').Trim()
        }
    }
    catch {
        return $null
    }
}

function Format-PowerGuardWakeReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Info,
        [pscustomobject]$Wake,
        [string]$Title = 'PowerGuard: computer resumed'
    )

    $body = Format-PowerGuardReport -Info $Info -Title $Title -ShutdownReason ([pscustomobject]@{
            Kind = 'wake'
            Text = 'This message was triggered by a sleep or hibernate wake event.'
        })
    if ($Wake) {
        $body += "`r`nWake event: $($Wake.Time.ToString('yyyy-MM-dd HH:mm:ss zzz'))`r`n$($Wake.Summary)`r`n"
    }
    else {
        $body += "`r`nWake event details were unavailable.`r`n"
    }
    return $body
}

function Install-PowerGuard {
    [CmdletBinding()]
    param(
        [string]$Root = 'C:\ProgramData\PowerGuard',
        [string]$SmtpHost = 'smtp.163.com',
        [int]$SmtpPort = 465,
        [string]$SmtpFrom = '',
        [string]$SmtpUser = '',
        [string[]]$Recipients = @(),
        [string]$CredentialFile,
        [string]$StartTime = '02:00',
        [string]$EndTime = '07:00',
        [ValidateRange(1, 1440)]
        [int]$IdleMinutes = 60,
        [ValidateRange(10, 600)]
        [int]$CountdownSeconds = 120,
        [switch]$SkipEmailTest
    )

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this installer from an elevated PowerShell window.'
    }
    if ([string]::IsNullOrWhiteSpace($CredentialFile)) {
        throw 'CredentialFile is required for non-interactive installation.'
    }
    if (-not (Test-Path -LiteralPath $CredentialFile -PathType Leaf)) {
        throw "Credential file not found: $CredentialFile"
    }
    if ([string]::IsNullOrWhiteSpace($SmtpUser)) {
        throw 'SmtpUser is required.'
    }
    if ([string]::IsNullOrWhiteSpace($SmtpFrom)) {
        $SmtpFrom = $SmtpUser
    }

    $recipientList = @($Recipients | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    if ($recipientList.Count -eq 0) {
        $recipientList = @($SmtpUser)
    }
    foreach ($address in @($recipientList) + @($SmtpFrom)) {
        if ($address -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
            throw "Invalid email address: $address"
        }
    }
    if ($SmtpPort -ne 465 -or [string]::IsNullOrWhiteSpace($SmtpHost)) {
        throw 'PowerGuard supports implicit TLS SMTP on port 465 only.'
    }

    $start = ConvertTo-PowerGuardClockTime -Value $StartTime -Name 'StartTime'
    $end = ConvertTo-PowerGuardClockTime -Value $EndTime -Name 'EndTime'
    if ($start -eq $end) {
        throw 'StartTime and EndTime must be different.'
    }
    $duration = if ($end -gt $start) { $end - $start } else { $end.AddDays(1) - $start }

    $paths = Get-PowerGuardPaths -Root $Root
    Initialize-PowerGuardState -Paths $paths
    $scriptRoot = $PSScriptRoot
    foreach ($name in @('PowerGuard.psm1', 'StartupNotify.ps1', 'IdleShutdown.ps1')) {
        $source = Join-Path $scriptRoot $name
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            throw "Missing installer source: $source"
        }
        Copy-Item -LiteralPath $source -Destination (Join-Path $paths.Scripts $name) -Force
    }

    $config = [ordered]@{
        Version      = 1
        InstalledAt  = (Get-Date).ToString('o')
        ComputerName = $env:COMPUTERNAME
        Smtp         = [ordered]@{
            Host = $SmtpHost
            Port = $SmtpPort
            From = $SmtpFrom
        }
        Recipients   = @($recipientList)
        Shutdown     = [ordered]@{
            StartTime        = $StartTime
            EndTime          = $EndTime
            IdleMinutes      = $IdleMinutes
            CountdownSeconds = $CountdownSeconds
        }
    }
    $config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $paths.Config -Encoding UTF8

    $password = (Get-Content -LiteralPath $CredentialFile -Raw).Trim()
    if ([string]::IsNullOrWhiteSpace($password)) {
        throw 'SMTP credential file is empty.'
    }
    try {
        $secretInfo = Protect-PowerGuardSecret -Paths $paths -UserName $SmtpUser -Password $password
    }
    finally {
        $password = $null
    }

    $credentialCheck = Unprotect-PowerGuardSecret -Paths $paths
    if ($credentialCheck.UserName -ne $SmtpUser -or [string]::IsNullOrEmpty($credentialCheck.Password)) {
        throw 'Machine-level DPAPI credential round trip failed.'
    }
    $credentialCheck.Password = $null

    if (-not $SkipEmailTest) {
        $testMessageId = Send-PowerGuardMailWithRetry -Paths $paths -Config (Get-PowerGuardConfig -Paths $paths) -Subject ("[TEST] PowerGuard on {0}" -f $env:COMPUTERNAME) -BodyText (Format-PowerGuardTestBody) -Tag 'install-test' -Attempts 3
    }

    $powerShellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $startupArguments = @(
        '-NoLogo'
        '-NoProfile'
        '-NonInteractive'
        '-ExecutionPolicy Bypass'
        '-File'
        ('"{0}"' -f (Join-Path $paths.Scripts 'StartupNotify.ps1'))
        '-Root'
        ('"{0}"' -f $Root)
    ) -join ' '
    $startupTrigger = New-ScheduledTaskTrigger -AtStartup
    $startupTrigger.Delay = 'PT45S'
    $startupSettings = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask `
        -TaskName 'PowerGuard-StartupNotify' `
        -TaskPath '\' `
        -Description 'Email a boot report without requiring a Windows desktop login.' `
        -Action (New-ScheduledTaskAction -Execute $powerShellPath -Argument $startupArguments) `
        -Trigger $startupTrigger `
        -Settings $startupSettings `
        -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) `
        -Force | Out-Null

    $shutdownArguments = @(
        '-NoLogo'
        '-NoProfile'
        '-NonInteractive'
        '-ExecutionPolicy Bypass'
        '-WindowStyle'
        'Hidden'
        '-File'
        ('"{0}"' -f (Join-Path $paths.Scripts 'IdleShutdown.ps1'))
        '-Root'
        ('"{0}"' -f $Root)
    ) -join ' '
    $shutdownTrigger = New-ScheduledTaskTrigger -Daily -At $StartTime
    $shutdownTrigger.Repetition = (New-ScheduledTaskTrigger -Once -At $StartTime `
        -RepetitionInterval (New-TimeSpan -Minutes 5) `
        -RepetitionDuration $duration).Repetition
    $shutdownSettings = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask `
        -TaskName 'PowerGuard-IdleShutdown' `
        -TaskPath '\' `
        -Description 'Between the configured hours, prompt and shut down after the configured keyboard and mouse idle time.' `
        -Action (New-ScheduledTaskAction -Execute $powerShellPath -Argument $shutdownArguments) `
        -Trigger $shutdownTrigger `
        -Settings $shutdownSettings `
        -Principal (New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest) `
        -Force | Out-Null

    & "$env:SystemRoot\System32\icacls.exe" $Root /inheritance:r `
        /grant:r 'SYSTEM:(OI)(CI)(F)' 'Administrators:(OI)(CI)(F)' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls failed while locking down $Root."
    }

    $legacyTasksRemoved = Remove-PowerGuardLegacyTasks
    $startupTask = Get-PowerGuardTaskSnapshot -TaskName $script:TaskNames[0]
    $shutdownTask = Get-PowerGuardTaskSnapshot -TaskName $script:TaskNames[2]
    return [pscustomobject]@{
        Root             = $Root
        Smtp             = '{0}:{1}' -f $SmtpHost, $SmtpPort
        From             = $SmtpFrom
        Recipients       = @($recipientList) -join ', '
        SmtpSecret       = $secretInfo.Path
        StartupTask      = '{0} ({1})' -f $startupTask.TaskName, $startupTask.State
        ShutdownTask     = '{0} ({1})' -f $shutdownTask.TaskName, $shutdownTask.State
        ShutdownWindow   = '{0}-{1}' -f $StartTime, $EndTime
        IdleMinutes      = $IdleMinutes
        CountdownSeconds = $CountdownSeconds
        TestMessageId    = if ($SkipEmailTest) { $null } else { $testMessageId }
        LegacyTasksRemoved = @($legacyTasksRemoved) -join ', '
        Log              = $paths.Log
    }
}

function Register-PowerGuardWakeTask {
    [CmdletBinding()]
    param(
        [string]$Root = 'C:\ProgramData\PowerGuard'
    )

    $paths = Get-PowerGuardPaths -Root $Root
    $powerShellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = @(
        '-NoLogo'
        '-NoProfile'
        '-NonInteractive'
        '-ExecutionPolicy Bypass'
        '-File'
        ('"{0}"' -f (Join-Path $paths.Scripts 'StartupNotify.ps1'))
        '-Root'
        ('"{0}"' -f $Root)
        '-Event'
        'wake'
    ) -join ' '
    $escapedArguments = [Security.SecurityElement]::Escape($arguments)
    $escapedCommand = [Security.SecurityElement]::Escape($powerShellPath)
    $subscription = '&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name=''Microsoft-Windows-Power-Troubleshooter''] and (EventID=1)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;'
    $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Email a resume report after the laptop wakes from sleep or hibernate.</Description>
    <URI>\PowerGuard-WakeNotify</URI>
  </RegistrationInfo>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <StartWhenAvailable>true</StartWhenAvailable>
  </Settings>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>$subscription</Subscription>
      <Delay>PT30S</Delay>
    </EventTrigger>
  </Triggers>
  <Actions Context="Author">
    <Exec>
      <Command>$escapedCommand</Command>
      <Arguments>$escapedArguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@
    $tempXml = Join-Path $env:TEMP ('powerguard-wake-{0}.xml' -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tempXml, $taskXml, [Text.Encoding]::Unicode)
        Register-ScheduledTask -TaskName 'PowerGuard-WakeNotify' -Xml (Get-Content -LiteralPath $tempXml -Raw) -Force | Out-Null
    }
    finally {
        Remove-Item -LiteralPath $tempXml -Force -ErrorAction SilentlyContinue
    }
    $taskXml = Export-ScheduledTask -TaskName 'PowerGuard-WakeNotify'
    if ($taskXml -notmatch '<EventTrigger>' -or $taskXml -notmatch '<UserId>S-1-5-18</UserId>') {
        throw 'Wake task registration did not produce the expected SYSTEM event trigger.'
    }
    return [pscustomobject]@{
        TaskName  = 'PowerGuard-WakeNotify'
        State     = 'Ready'
        Principal = 'SYSTEM'
        Trigger   = 'Microsoft-Windows-Power-Troubleshooter/EventID=1'
    }
}

function Uninstall-PowerGuard {
    [CmdletBinding()]
    param(
        [string]$Root = 'C:\ProgramData\PowerGuard',
        [switch]$KeepData
    )

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this uninstaller from an elevated PowerShell window.'
    }

    $taskNames = @($script:TaskNames) + @($script:LegacyTaskNames)
    foreach ($taskName in $taskNames) {
        [void](Remove-PowerGuardScheduledTask -TaskName $taskName)
    }

    if (-not $KeepData -and (Test-Path -LiteralPath $Root)) {
        $resolved = [IO.Path]::GetFullPath($Root).TrimEnd('\')
        if ($resolved -notin @('C:\ProgramData\PowerGuard', 'C:\ProgramData\CodexPowerGuard')) {
            throw "Refusing to remove unexpected path: $resolved"
        }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
