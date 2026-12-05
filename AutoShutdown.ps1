[CmdletBinding()]
param(
    [string]$StartTime = '22:00',
    [string]$CutoffTime = '22:58',
    [ValidateRange(30, 600)]
    [int]$CutoffPromptSeconds = 120,
    [ValidateRange(20, 300)]
    [int]$ShutdownReserveSeconds = 20,
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 60,
    [ValidateRange(1, 100)]
    [int]$LowBatteryPercent = 20,
    [ValidateRange(5, 600)]
    [int]$CountdownSeconds = 60,
    [ValidateRange(5, 60)]
    [int]$CheckSeconds = 15,
    [switch]$MonitorOnly,
    [switch]$TestPopup,
    [switch]$IgnoreInputForTest,
    [switch]$SendTestEmail,
    [switch]$SelfTest,
    [switch]$SimulateRemoteState,
    [switch]$SimulateNoRemote,
    [switch]$SimulateInEveningWindow,
    [switch]$SimulateOnBattery,
    [ValidateRange(1, 99)]
    [int]$SimulateBatteryPercent = 19,
    [ValidateRange(0, 100000)]
    [int]$SimulateIdleMinutes = 0,
    [switch]$DryRun,
    [switch]$Status,
    [switch]$ScheduledStartCatchUp,
    [switch]$ScheduledCutoffCatchUp,
    [switch]$SystemCutoffGuard,
    [switch]$KeepAwakeGuard,
    [switch]$BatteryGuard
)

$ErrorActionPreference = 'Stop'

$emailModule = Join-Path $PSScriptRoot 'EmailNotification.ps1'
if (-not (Test-Path -LiteralPath $emailModule -PathType Leaf)) {
    throw "Missing EmailNotification.ps1 beside AutoShutdown.ps1: $emailModule"
}
. $emailModule

$stateDir = 'C:\ProgramData\CodexAutoShutdown'
$logDir = Join-Path $stateDir 'logs'
$logPath = Join-Path $logDir 'auto-shutdown.log'
$monitorMutexName = 'Local\CodexAutoShutdown.Monitor'
$batteryMutexName = 'Local\CodexAutoShutdown.BatteryGuard'
$batteryStopEventName = 'Local\CodexAutoShutdown.BatteryGuardStop'

function Initialize-StateDirectory {
    [void](New-Item -ItemType Directory -Path $stateDir -Force)
    [void](New-Item -ItemType Directory -Path $logDir -Force)

    $log = Get-Item -LiteralPath $logPath -ErrorAction SilentlyContinue
    if ($log -and $log.Length -ge 1MB) {
        $archive = Join-Path $logDir ('auto-shutdown-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Move-Item -LiteralPath $logPath -Destination $archive
    }
}

function Hide-ConsoleWindow {
    if (-not ('CodexAutoShutdown.ConsoleWindow' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace CodexAutoShutdown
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

    [CodexAutoShutdown.ConsoleWindow]::Hide()
}

function Write-Log {
    param(
        [Parameter(Mandatory)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    Initialize-StateDirectory
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

function ConvertTo-ClockTime {
    param(
        [Parameter(Mandatory)]
        [string]$Value,
        [Parameter(Mandatory)]
        [string]$Name
    )

    $parsed = [datetime]::MinValue
    $formats = [string[]]@('H:mm', 'HH:mm')
    if (-not [datetime]::TryParseExact($Value, $formats, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        throw "$Name must use HH:mm format, for example 22:00."
    }
    return $parsed.TimeOfDay
}

function Resolve-EveningSchedule {
    param(
        [Parameter(Mandatory)]
        [datetime]$Now,
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$Cutoff,
        [Parameter(Mandatory)]
        [int]$PromptSeconds
    )

    $resolvedStart = $Now.Date.Add($Start)
    $resolvedCutoff = $Now.Date.Add($Cutoff)

    if ($Now.Ticks -ge $resolvedCutoff.Ticks) {
        $resolvedStart = $resolvedStart.AddDays(1)
        $resolvedCutoff = $resolvedCutoff.AddDays(1)
    }

    [pscustomobject]@{
        StartAt = $resolvedStart
        CutoffAt = $resolvedCutoff
        CutoffPromptAt = $resolvedCutoff.AddSeconds(-$PromptSeconds)
    }
}

function Resolve-CutoffCatchUpSchedule {
    param(
        [Parameter(Mandatory)]
        [datetime]$Now,
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$Cutoff
    )

    $todayCutoff = $Now.Date.Add($Cutoff)
    $todayStart = $Now.Date.Add($Start)
    if ($Now -ge $todayStart -and $Now -lt $todayCutoff) {
        return [pscustomobject]@{
            StartAt = $todayStart
            CutoffAt = $todayCutoff
        }
    }

    return $null
}

function Get-IdleSeconds {
    if (-not ('CodexAutoShutdown.LastInput' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace CodexAutoShutdown
{
    public static class LastInput
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        public static double GetIdleSeconds()
        {
            LASTINPUTINFO info = new LASTINPUTINFO();
            info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));

            if (!GetLastInputInfo(ref info))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }

            long idleMilliseconds = unchecked((long)(Environment.TickCount - (int)info.dwTime));
            return ConvertMillisecondsToSeconds(idleMilliseconds);
        }

        public static double ConvertMillisecondsToSeconds(long milliseconds)
        {
            return milliseconds / 1000.0;
        }
    }
}
'@
    }

    return [CodexAutoShutdown.LastInput]::GetIdleSeconds()
}

function Test-IsLoopbackAddress {
    param([string]$Address)

    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$ip)) {
        return $false
    }
    if ($ip.IsIPv4MappedToIPv6) {
        $ip = $ip.MapToIPv4()
    }
    return [System.Net.IPAddress]::IsLoopback($ip)
}

function Get-ActiveRdpSession {
    $sessions = @()
    try {
        $sessions = @(qwinsta 2>$null)
    }
    catch {
        Write-Log ("RDP session query failed: {0}" -f $_.Exception.Message) -Level WARN
        return $false
    }

    foreach ($line in $sessions) {
        if ($line -match '(?i)^\s*rdp-tcp(?:#\d+)?\s+\S+.*?\s+(Active|活动)\b') {
            return $true
        }
    }

    try {
        return @(
            Get-NetTCPConnection -State Established -ErrorAction Stop |
                Where-Object {
                    $_.LocalPort -eq 3389 -and
                    $_.RemoteAddress -notin @('127.0.0.1', '::1') -and
                    -not (Test-IsLoopbackAddress $_.RemoteAddress)
                }
        ).Count -gt 0
    }
    catch {
        Write-Log ("RDP TCP query failed: {0}" -f $_.Exception.Message) -Level WARN
        return $false
    }
}

function Get-RemoteSessionState {
    param(
        [hashtable]$PreviousProcessSnapshot,
        [datetime]$PreviousSampleAt,
        [Nullable[datetime]]$StickyRemoteUntil
    )

    $reasons = [System.Collections.Generic.List[string]]::new()
    $probeErrors = [System.Collections.Generic.List[string]]::new()
    $tcp = @()
    $now = Get-Date
    $processSnapshot = @{}

    if (Get-ActiveRdpSession) {
        $reasons.Add('RDP 活动会话')
    }

    try {
        $tcp = @(Get-NetTCPConnection -State Established -ErrorAction Stop)
    }
    catch {
        $probeErrors.Add("TCP: $($_.Exception.Message)")
    }

    $toolDefinitions = @(
        [pscustomobject]@{
            Name = '任何远程软件'
            Processes = @(
                'GameViewer', 'GameViewerServer', 'GameViewerHealthd', 'uuyc-mux', 'uuyc-cli',
                'ToDesk', 'ToDesk_Session',
                'SunloginClient', 'SunloginRemote', 'SunloginClient_Desktop',
                'AweSun', 'AweSunCore', 'awesun_guard',
                'AnyDesk', 'TeamViewer', 'rustdesk', 'parsecd',
                'remoting_host', 'remoting_desktop',
                'winvnc', 'vncserver', 'tvnserver',
                'QuickAssist', 'msra'
            )
            ServiceNames = @('GameViewerService', 'ToDesk_Service', 'SunloginService')
            CloudPorts = @(80, 443)
        }
    )

    $processes = @()
    try {
        $processes = @(Get-Process -ErrorAction Stop)
    }
    catch {
        $probeErrors.Add("Processes: $($_.Exception.Message)")
    }

    $installedTools = @($processes | Where-Object { $toolDefinitions[0].Processes -contains $_.ProcessName })
    $runningServices = @(
        foreach ($serviceName in $toolDefinitions[0].ServiceNames) {
            $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
            if ($service -and $service.Status -eq 'Running') {
                $serviceName
            }
        }
    )

    $ioByPid = @{}
    try {
        foreach ($counter in @(Get-CimInstance Win32_PerfRawData_PerfProc_Process -ErrorAction Stop)) {
            if ($counter.IDProcess -gt 0) {
                $ioByPid[[int]$counter.IDProcess] = [double]$counter.IODataBytesPersec
            }
        }
    }
    catch {
        $probeErrors.Add("Process IO: $($_.Exception.Message)")
    }

    # UU/ToDesk 的 streamer 日志只在真正串流时增长；配置文件会定时刷新，不能作为会话证据。
    $streamerLogBytes = $null
    $streamerLogLastWrite = $null
    $uuProcesses = @($installedTools | Where-Object { $_.ProcessName -eq 'GameViewerServer' })
    $uuProcess = $uuProcesses | Select-Object -First 1
    foreach ($candidate in $uuProcesses) {
        if (-not $candidate.Path) {
            continue
        }
        try {
            $logDirectory = Join-Path (Split-Path (Split-Path $candidate.Path)) 'log\server\log'
            $candidateLog = Get-ChildItem -LiteralPath $logDirectory -Filter 'streamer_log_controlled_*.slog' -File -ErrorAction Stop |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
            if ($candidateLog -and (-not $streamerLogLastWrite -or $candidateLog.LastWriteTime -gt $streamerLogLastWrite)) {
                $streamerLogBytes = [double]$candidateLog.Length
                $streamerLogLastWrite = $candidateLog.LastWriteTime
            }
        }
        catch {
            continue
        }
    }

    if ($tcp.Count -gt 0) {
        foreach ($process in $installedTools) {
            $connections = @(
                $tcp | Where-Object {
                    $_.OwningProcess -eq $process.Id -and
                    -not (Test-IsLoopbackAddress $_.RemoteAddress)
                }
            )
            $peerConnections = @(
                $connections | Where-Object {
                    $toolDefinitions[0].CloudPorts -notcontains [int]$_.RemotePort
                }
            )

            $started = $null
            try {
                $started = $process.StartTime.ToUniversalTime().ToString('o')
            }
            catch {
                $probeErrors.Add("StartTime for PID $($process.Id): $($_.Exception.Message)")
            }

            $io = $null
            if ($ioByPid.ContainsKey([int]$process.Id)) {
                $io = $ioByPid[[int]$process.Id]
            }
            $previous = $null
            if ($PreviousProcessSnapshot -and $PreviousProcessSnapshot.ContainsKey([string]$process.Id)) {
                $previous = $PreviousProcessSnapshot[[string]$process.Id]
            }

            $ioRate = 0.0
            $elapsedMinutes = 0.0
            if ($null -ne $io -and $previous -and $previous.started -eq $started -and $PreviousSampleAt) {
                $elapsedMinutes = ($now - $PreviousSampleAt).TotalMinutes
                if ($elapsedMinutes -ge 0.3 -and $elapsedMinutes -le 5) {
                    $ioRate = [math]::Max(0, ($io - [double]$previous.io) / $elapsedMinutes)
                }
            }

            foreach ($peer in $peerConnections) {
                $connectionText = (
                    '{0} 已建立远程连接 {1}:{2}' -f
                    $process.ProcessName,
                    $peer.RemoteAddress,
                    $peer.RemotePort
                )
                $reasons.Add($connectionText)
            }

            $processName = [string]$process.ProcessName
            if ($connections.Count -gt 0 -and $ioRate -ge 2MB) {
                $ioText = (
                    '{0} 远程连接持续传输，IO {1:N1} MB/分钟' -f
                    $processName,
                    ($ioRate / 1MB)
                )
                $reasons.Add($ioText)
            }

            $processSnapshot[[string]$process.Id] = @{
                name = $processName
                started = $started
                io = $io
            }
        }
    }

    if ($null -ne $streamerLogBytes -and $PreviousProcessSnapshot -and
        $PreviousProcessSnapshot.ContainsKey('UuStreamerLogBytes')) {
        $previousLogBytes = [double]$PreviousProcessSnapshot['UuStreamerLogBytes']
        $previousLogWrite = [datetime]$PreviousProcessSnapshot['UuStreamerLogWrite']
        $logGrowth = $streamerLogBytes - $previousLogBytes
        if ($streamerLogLastWrite -gt $previousLogWrite -and $logGrowth -ge 16KB) {
            $logText = ('UU 串流日志增长 {0:N0} KB，正在串流' -f ($logGrowth / 1KB))
            $reasons.Add($logText)
        }
    }

    if ($null -ne $streamerLogBytes) {
        $processSnapshot['UuStreamerLogBytes'] = $streamerLogBytes
        $processSnapshot['UuStreamerLogWrite'] = $streamerLogLastWrite
    }

    if ($StickyRemoteUntil.HasValue -and $now -lt $StickyRemoteUntil.Value -and $reasons.Count -eq 0) {
        $reasons.Add('保持远程会话状态，等待连接恢复或静默期结束')
    }

    $separator = '; '
    [pscustomobject]@{
        IsRemote = ($reasons.Count -gt 0)
        Reasons = ($reasons -join $separator)
        ProbeSucceeded = ($probeErrors.Count -eq 0)
        ProbeErrors = ($probeErrors -join $separator)
        InstalledRemoteTools = (@($installedTools | ForEach-Object ProcessName | Select-Object -Unique) -join ', ')
        RunningRemoteServices = ($runningServices -join ', ')
        RemoteToolPresent = (($installedTools.Count -gt 0) -or ($runningServices.Count -gt 0))
        ProcessSnapshot = $processSnapshot
        SampleAt = $now
    }
}

function Get-PowerState {
    if ($SimulateOnBattery) {
        return [pscustomobject]@{
            HasBattery = $true
            OnAcPower = $false
            ChargePercent = $SimulateBatteryPercent
            Simulated = $true
        }
    }

    $battery = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
    if (-not $battery) {
        return [pscustomobject]@{
            HasBattery = $false
            OnAcPower = $true
            ChargePercent = $null
        }
    }

    $status = $null
    try {
        $status = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop |
            Select-Object -First 1
    }
    catch {
        Write-Log ("BatteryStatus query failed; using Win32_Battery: {0}" -f $_.Exception.Message) -Level WARN
    }

    $online = if ($null -ne $status.PowerOnline) {
        [bool]$status.PowerOnline
    }
    else {
        [bool]($battery.BatteryStatus -in @(2, 6, 7, 8, 9))
    }

    [pscustomobject]@{
        HasBattery = $true
        OnAcPower = $online
        ChargePercent = [int]$battery.EstimatedChargeRemaining
    }
}

function Get-StatusSnapshot {
    $now = Get-Date
    $start = ConvertTo-ClockTime -Value $StartTime -Name 'StartTime'
    $cutoffClock = ConvertTo-ClockTime -Value $CutoffTime -Name 'CutoffTime'
    $schedule = Resolve-EveningSchedule -Now $now -Start $start -Cutoff $cutoffClock -PromptSeconds $CutoffPromptSeconds
    if ($SimulateInEveningWindow) {
        $schedule = [pscustomobject]@{
            StartAt = $now.Date
            CutoffAt = $now.AddHours(2)
            CutoffPromptAt = $now.AddHours(2).AddSeconds(-$CutoffPromptSeconds)
        }
    }
    $realIdleSeconds = Get-IdleSeconds
    $idleSeconds = if ($SimulateIdleMinutes -gt 0) {
        [double]$SimulateIdleMinutes * 60
    }
    else {
        $realIdleSeconds
    }
    $remote = if ($SimulateRemoteState) {
        [pscustomobject]@{
            IsRemote = $true
            Reasons = 'SIMULATION: remote session'
            ProbeSucceeded = $true
            ProbeErrors = ''
            InstalledRemoteTools = 'Simulation'
            RunningRemoteServices = ''
            RemoteToolPresent = $true
            ProcessSnapshot = @{}
            SampleAt = $now
        }
    }
    elseif ($SimulateNoRemote) {
        [pscustomobject]@{
            IsRemote = $false
            Reasons = 'SIMULATION: no remote session'
            ProbeSucceeded = $true
            ProbeErrors = ''
            InstalledRemoteTools = 'Simulation'
            RunningRemoteServices = ''
            RemoteToolPresent = $true
            ProcessSnapshot = @{}
            SampleAt = $now
        }
    }
    else {
        Get-RemoteSessionState
    }
    $power = Get-PowerState

    [pscustomobject]@{
        YouAreUsingRemote = $remote.IsRemote
        RemoteToolInstalled = $remote.RemoteToolPresent
        Remote = $remote
        Power = $power
        Schedule = $schedule
        IsInEveningWindow = ($now -ge $schedule.StartAt -and $now -lt $schedule.CutoffAt)
        IdleSeconds = $idleSeconds
        RealIdleSeconds = $realIdleSeconds
        IdleMinutes = [math]::Floor($idleSeconds / 60)
    }
}

function Show-ShutdownPrompt {
    param(
        [Parameter(Mandatory)]
        [int]$Seconds,
        [Parameter(Mandatory)]
        [string]$Reason,
        [Parameter(Mandatory)]
        [string]$ReasonText,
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
        $form.ClientSize = [System.Drawing.Size]::new(560, 280)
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
        $titleLabel.SetBounds(28, 22, 504, 38)

        $messageLabel.Text = $ReasonText
        $messageLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 11)
        $messageLabel.ForeColor = [System.Drawing.Color]::FromArgb(64, 64, 64)
        $messageLabel.SetBounds(30, 72, 500, 104)

        $countdownLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
        $countdownLabel.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40)
        $countdownLabel.SetBounds(30, 192, 300, 32)

        $cancelButton.Text = '取消关机'
        $cancelButton.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
        $cancelButton.SetBounds(402, 217, 128, 40)
        $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $cancelButton.FlatStyle = [System.Windows.Forms.FlatStyle]::System

        $form.AcceptButton = $cancelButton
        $form.CancelButton = $cancelButton
        $form.Controls.AddRange([System.Windows.Forms.Control[]]@(
            $titleLabel,
            $messageLabel,
            $countdownLabel,
            $cancelButton
        ))

        $countdownLabel.Text = "剩余 {0} 秒后关机" -f $Seconds

        $timer.Interval = 1000
        $timer.Add_Tick({
            try {
                $remaining = [int][math]::Ceiling(($deadline - [DateTime]::UtcNow).TotalSeconds)
                if ($remaining -le 0) {
                    $timer.Stop()
                    $form.Tag = 'shutdown'
                    $form.Close()
                    return
                }

                $countdownLabel.Text = "剩余 {0} 秒后关机" -f $remaining

                if ($Reason -in @('Idle', 'LowBattery') -and -not $IgnoreInput -and
                    [DateTime]::UtcNow -ge $ignoreInputUntil -and (Get-IdleSeconds) -lt 2) {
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

        if ($form.Tag -eq 'shutdown') {
            return 'shutdown'
        }
        if ($form.Tag -eq 'input') {
            return 'input'
        }
        return 'cancelled'
    }
    finally {
        $timer.Dispose()
        $form.Dispose()
    }
}

function Get-ShutdownReasonText {
    param(
        [Parameter(Mandatory)]
        [string]$Reason,
        [int]$IdleForMinutes,
        [string]$RemoteDetail,
        [int]$BatteryPercent,
        [string]$CutoffTime
    )

    switch ($Reason) {
        'Remote' {
            "检测到电脑正在被远程控制。`r`n`r`n即使没有键盘或鼠标操作，电脑也会在 {0} 前正常关机。`r`n原因：{1}" -f $CutoffTime, $RemoteDetail
        }
        'LowBattery' {
            "电脑已断开电源，电量剩余 {0}%，且连续 {1} 分钟没有键盘或鼠标操作。`r`n`r`n电脑将正常保存并关闭正在运行的软件后关机。" -f $BatteryPercent, $IdleForMinutes
        }
        default {
            "已经连续 {0} 分钟没有键盘或鼠标操作。`r`n`r`n电脑将正常保存并关闭正在运行的软件后关机。" -f $IdleForMinutes
        }
    }
}

function Send-ShutdownEmailSafely {
    param(
        [Parameter(Mandatory)]
        [string]$Reason,
        [Parameter(Mandatory)]
        [string]$ReasonText,
        [int]$IdleForMinutes,
        [string]$RemoteDetail,
        [int]$BatteryPercent,
        [string]$CutoffTime
    )

    try {
        $config = Get-EmailConfiguration
        if (-not $config) {
            throw 'Email configuration file does not exist.'
        }

        $reasonLabel = switch ($Reason) {
            'Remote' { '检测到远程控制' }
            'LowBattery' { '电池电量低' }
            'Cutoff' { '校园网断网前兜底' }
            'Idle' { '长时间无键鼠操作' }
            'Test' { '邮件测试' }
            default { $Reason }
        }
        $details = @(
            "计算机：$env:COMPUTERNAME"
            "原因：$reasonLabel"
            "时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        )
        if ($IdleForMinutes -gt 0) {
            $details += "键鼠空闲：$IdleForMinutes 分钟"
        }
        if ($BatteryPercent -gt 0) {
            $details += "电池电量：$BatteryPercent%"
        }
        $body = @"
PowerGuard 正在请求 Windows 正常关机。

$($details -join "`r`n")

关机前会请求正在运行的软件保存并关闭，不会强制结束进程。
"@
        $messageId = Send-ShutdownNotification `
            -Subject "[$env:COMPUTERNAME] PowerGuard 自动关机：$reasonLabel" `
            -Body $body `
            -ConfigPath $config.ConfigPath
        Write-Log "Shutdown notification email sent. Message-ID=$messageId"
        return $true
    }
    catch {
        Write-Log ("Shutdown notification email failed: {0}" -f $_.Exception.Message) -Level ERROR
        return $false
    }
}

function Set-ShutdownCancelMarker {
    param(
        [Parameter(Mandatory)]
        [datetime]$CutoffAt
    )

    try {
        $path = Join-Path $stateDir 'cancelled.txt'
        [IO.File]::WriteAllText($path, $CutoffAt.ToString('o'), [Text.Encoding]::UTF8)
        Write-Log 'User cancelled this evening shutdown; another prompt will not be shown tonight.'
    }
    catch {
        Write-Log ("Could not record shutdown cancellation: {0}" -f $_.Exception.Message) -Level WARN
    }
}

function Test-ShutdownCancelMarker {
    param(
        [Parameter(Mandatory)]
        [datetime]$CutoffAt
    )

    $path = Join-Path $stateDir 'cancelled.txt'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $false
    }
    try {
        $markerCutoff = [datetime]::ParseExact(
            (Get-Content -LiteralPath $path -Raw).Trim(),
            'o',
            [cultureinfo]::InvariantCulture
        )
        return ($markerCutoff.Date -eq $CutoffAt.Date)
    }
    catch {
        return $false
    }
}

function Test-EmailConfigurationStatus {
    param($Configuration)

    if (-not $Configuration) {
        return 'not configured'
    }

    try {
        $password = Get-StoredEmailPassword -CredentialTarget $Configuration.CredentialTarget
        if ($password) {
            return "configured; password stored in Credential Manager; server $($Configuration.SmtpServer):$($Configuration.SmtpPort)"
        }
        return 'config exists but Credential Manager password is missing'
    }
    catch {
        return ("configuration error: {0}" -f $_.Exception.Message)
    }
}

function Invoke-NormalShutdown {
    param(
        [Parameter(Mandatory)]
        [string]$Reason,
        [ValidateRange(1, 300)]
        [int]$DelaySeconds = 5
    )

    Write-Log ("Requesting normal shutdown in {0}s. Reason={1}." -f $DelaySeconds, $Reason)
    & "$env:SystemRoot\System32\shutdown.exe" /s /t $DelaySeconds /c 'Scheduled auto shutdown.'
    if ($LASTEXITCODE -ne 0) {
        throw "shutdown.exe exited with code $LASTEXITCODE."
    }
}

function Get-CutoffShutdownDelay {
    param(
        [Parameter(Mandatory)]
        [datetime]$Now,
        [Parameter(Mandatory)]
        [datetime]$CutoffAt
    )

    $secondsUntilCutoff = ($CutoffAt - $Now).TotalSeconds
    if ($secondsUntilCutoff -le 2) {
        return 5
    }

    return [int][math]::Max(1, [math]::Min(300, [math]::Floor($secondsUntilCutoff - 2)))
}

function Test-InteractiveUserLoggedOn {
    $sessions = @()
    try {
        $sessions = @(quser.exe 2>$null)
    }
    catch {
        Write-Log ("User session query failed: {0}" -f $_.Exception.Message) -Level WARN
        return $false
    }

    foreach ($line in $sessions) {
        if ($line -match '(?i)\b(Active|活动|Disc|断开)\b') {
            return $true
        }
    }

    return $false
}

function Resolve-SystemGuardDecision {
    param(
        [Parameter(Mandatory)]
        [datetime]$Now,
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$Cutoff,
        [Parameter(Mandatory)]
        [int]$PromptSeconds,
        [Parameter(Mandatory)]
        [bool]$UserLoggedOn,
        [Parameter(Mandatory)]
        [bool]$Cancelled
    )

    $schedule = Resolve-EveningSchedule `
        -Now $Now `
        -Start $Start `
        -Cutoff $Cutoff `
        -PromptSeconds $PromptSeconds
    if ($Now -lt $schedule.StartAt -or $Now -ge $schedule.CutoffAt) {
        return [pscustomobject]@{ Action = 'OutsideWindow'; Schedule = $schedule }
    }
    if ($UserLoggedOn) {
        return [pscustomobject]@{ Action = 'UserPresent'; Schedule = $schedule }
    }
    if ($Cancelled) {
        return [pscustomobject]@{ Action = 'Cancelled'; Schedule = $schedule }
    }
    if ($Now -lt $schedule.CutoffPromptAt) {
        return [pscustomobject]@{ Action = 'Wait'; Schedule = $schedule }
    }
    return [pscustomobject]@{ Action = 'Shutdown'; Schedule = $schedule }
}

function Invoke-SystemShutdownGuard {
    param(
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$Cutoff,
        [Parameter(Mandatory)]
        [int]$PromptSeconds,
        [Parameter(Mandatory)]
        [int]$ReserveSeconds,
        [Parameter(Mandatory)]
        [int]$CheckSeconds,
        [Parameter(Mandatory)]
        [string]$Reason
    )

    while ($true) {
        $now = Get-Date
        $schedule = Resolve-EveningSchedule `
            -Now $now `
            -Start $Start `
            -Cutoff $Cutoff `
            -PromptSeconds $PromptSeconds
        $userLoggedOn = Test-InteractiveUserLoggedOn
        $cancelled = Test-ShutdownCancelMarker -CutoffAt $schedule.CutoffAt
        $decision = Resolve-SystemGuardDecision `
            -Now $now `
            -Start $Start `
            -Cutoff $Cutoff `
            -PromptSeconds $PromptSeconds `
            -UserLoggedOn $userLoggedOn `
            -Cancelled $cancelled

        switch ($decision.Action) {
            'OutsideWindow' {
                Write-Log ("System guard outside the evening window ({0:HH:mm}-{1:HH:mm}); no action." -f
                    $decision.Schedule.StartAt,
                    $decision.Schedule.CutoffAt
                )
                return
            }
            'UserPresent' {
                Write-Log 'System guard: an interactive user is logged on; the user-level monitor owns shutdown handling.'
                return
            }
            'Cancelled' {
                Write-Log 'System guard: this evening shutdown was already cancelled by the user; no action.'
                return
            }
            'Wait' {
                $remaining = [math]::Ceiling(($decision.Schedule.CutoffPromptAt - $now).TotalSeconds)
                Start-Sleep -Seconds ([int][math]::Max(1, [math]::Min($CheckSeconds, $remaining)))
                continue
            }
            'Shutdown' {
                $power = Get-PowerState
                $delaySeconds = Get-CutoffShutdownDelay `
                    -Now $now `
                    -CutoffAt $decision.Schedule.CutoffAt
                $batteryPercent = if ($null -ne $power.ChargePercent) { [int]$power.ChargePercent } else { 0 }
                $reasonText = (
                    'No interactive user is logged on at the campus network cutoff. ' +
                    'Windows will close applications normally before shutdown.'
                )

                Write-Log ("System guard: no interactive user; scheduling normal shutdown in {0}s. Reason={1}; battery={2}%/{3}; reserve={4}s." -f
                    $delaySeconds,
                    $Reason,
                    $batteryPercent,
                    $(if ($power.OnAcPower) { 'AC' } else { 'battery' }),
                    $ReserveSeconds
                )
                Invoke-NormalShutdown -Reason $Reason -DelaySeconds $delaySeconds

                $emailSent = Send-ShutdownEmailSafely `
                    -Reason $Reason `
                    -ReasonText $reasonText `
                    -IdleForMinutes 0 `
                    -BatteryPercent $batteryPercent `
                    -CutoffTime $CutoffTime
                if (-not $emailSent) {
                    Write-Log 'System guard: email failed; scheduled local shutdown remains in place.' -Level WARN
                }
                return
            }
            default {
                Write-Log ("System guard returned an unknown action: {0}" -f $decision.Action) -Level WARN
                return
            }
        }
    }
}

function Invoke-KeepAwakeGuard {
    param(
        [Parameter(Mandatory)]
        [TimeSpan]$Start,
        [Parameter(Mandatory)]
        [TimeSpan]$Cutoff,
        [Parameter(Mandatory)]
        [int]$CheckSeconds
    )

    $now = Get-Date
    $schedule = Resolve-EveningSchedule `
        -Now $now `
        -Start $Start `
        -Cutoff $Cutoff `
        -PromptSeconds 120
    if ($now -lt $schedule.StartAt -or $now -ge $schedule.CutoffAt) {
        Write-Log ("Keep-awake guard outside the evening window ({0:HH:mm}-{1:HH:mm}); no action." -f
            $schedule.StartAt,
            $schedule.CutoffAt
        )
        return
    }

    if (-not ('CodexAutoShutdown.PowerRequest' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace CodexAutoShutdown
{
    public static class PowerRequest
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct REASON_CONTEXT
        {
            public uint Version;
            public uint Flags;
            public IntPtr SimpleReasonString;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr PowerCreateRequest(ref REASON_CONTEXT context);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PowerSetRequest(IntPtr request, int type);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PowerClearRequest(IntPtr request, int type);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        public static IntPtr Create(string reason)
        {
            REASON_CONTEXT context = new REASON_CONTEXT();
            context.Version = 0;
            context.Flags = 1;
            IntPtr text = Marshal.StringToHGlobalUni(reason);
            context.SimpleReasonString = text;
            try
            {
                IntPtr handle = PowerCreateRequest(ref context);
                if (handle == IntPtr.Zero || handle == new IntPtr(-1))
                {
                    throw new InvalidOperationException("PowerCreateRequest failed: " + Marshal.GetLastWin32Error());
                }
                return handle;
            }
            finally
            {
                Marshal.FreeHGlobal(text);
            }
        }

        public static void Acquire(IntPtr handle)
        {
            if (!PowerSetRequest(handle, 1))
            {
                throw new InvalidOperationException("PowerSetRequest failed: " + Marshal.GetLastWin32Error());
            }
        }

        public static void Release(IntPtr handle)
        {
            PowerClearRequest(handle, 1);
            CloseHandle(handle);
        }
    }
}
'@
    }

    $request = [IntPtr]::Zero
    try {
        $request = [CodexAutoShutdown.PowerRequest]::Create('Codex evening network cutoff')
        [CodexAutoShutdown.PowerRequest]::Acquire($request)
        Write-Log ("Keep-awake guard started until {0:HH:mm}." -f $schedule.CutoffAt)
        while ((Get-Date) -lt $schedule.CutoffAt) {
            $remaining = [math]::Ceiling(($schedule.CutoffAt - (Get-Date)).TotalSeconds)
            Start-Sleep -Seconds ([int][math]::Max(1, [math]::Min($CheckSeconds, $remaining)))
        }
    }
    finally {
        if ($request -ne [IntPtr]::Zero) {
            [CodexAutoShutdown.PowerRequest]::Release($request)
        }
    }
}

function Invoke-BatteryGuard {
    param(
        [Parameter(Mandatory)]
        [int]$ThresholdPercent,
        [Parameter(Mandatory)]
        [int]$IdleMinutes,
        [Parameter(Mandatory)]
        [int]$CountdownSeconds,
        [Parameter(Mandatory)]
        [int]$CheckSeconds
    )

    $guardMutex = [Threading.Mutex]::new($false, $batteryMutexName)
    $ownsMutex = $false
    try {
        $ownsMutex = $guardMutex.WaitOne(0)
    }
    catch [Threading.AbandonedMutexException] {
        $ownsMutex = $true
    }
    if (-not $ownsMutex) {
        Write-Log 'Battery guard is already running; duplicate instance exited.'
        $guardMutex.Dispose()
        return
    }

    $stopSignal = [Threading.EventWaitHandle]::new(
        $false,
        [Threading.EventResetMode]::AutoReset,
        $batteryStopEventName
    )

    if (-not ('CodexAutoShutdown.PowerEventWatcher' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Management;
using System.Threading;

namespace CodexAutoShutdown
{
    public sealed class PowerEventWatcher : IDisposable
    {
        private readonly ManagementEventWatcher acdcWatcher;
        private readonly ManagementEventWatcher batteryWatcher;
        private readonly AutoResetEvent changed = new AutoResetEvent(false);

        public PowerEventWatcher()
        {
            acdcWatcher = new ManagementEventWatcher(
                new WqlEventQuery(
                    "SELECT * FROM __InstanceModificationEvent WITHIN 10 " +
                    "WHERE TargetInstance ISA 'Win32_ComputerSystem'"));
            batteryWatcher = new ManagementEventWatcher(
                new WqlEventQuery(
                    "SELECT * FROM __InstanceModificationEvent WITHIN 10 " +
                    "WHERE TargetInstance ISA 'Win32_Battery'"));
            acdcWatcher.EventArrived += OnEvent;
            batteryWatcher.EventArrived += OnEvent;
        }

        public void Start()
        {
            acdcWatcher.Start();
            batteryWatcher.Start();
        }

        public static int WaitWithStop(PowerEventWatcher watcher, TimeSpan timeout, WaitHandle stopSignal)
        {
            return WaitHandle.WaitAny(new WaitHandle[] { stopSignal, watcher.changed }, timeout);
        }

        private void OnEvent(object sender, EventArrivedEventArgs args)
        {
            changed.Set();
        }

        public void Dispose()
        {
            acdcWatcher.Dispose();
            batteryWatcher.Dispose();
            changed.Dispose();
        }
    }
}
'@ -ReferencedAssemblies System.Management
    }

    $watcher = [CodexAutoShutdown.PowerEventWatcher]::new()
    $lastLoggedState = $null
    $suppressUntilReset = $false
    try {
        $watcher.Start()
        Write-Log ("Battery guard started; threshold={0}%; idle={1}m." -f $ThresholdPercent, $IdleMinutes)

        while ($true) {
            $power = Get-PowerState
            $idleSeconds = Get-IdleSeconds
            $isLow = (
                $power.HasBattery -and
                -not $power.OnAcPower -and
                $power.ChargePercent -lt $ThresholdPercent
            )

            if ($suppressUntilReset -and ($power.OnAcPower -or $idleSeconds -lt ($IdleMinutes * 60))) {
                $suppressUntilReset = $false
                Write-Log 'Battery guard: warning cancellation cleared after power or input state changed.'
            }

            $state = '{0}/{1}%/{2}/{3}' -f $power.OnAcPower, $power.ChargePercent, [math]::Floor($idleSeconds / 60), $suppressUntilReset
            if ($state -ne $lastLoggedState) {
                Write-Log ("Battery guard state: AC={0}; charge={1}%; idle={2}m; low={3}; suppressed={4}." -f
                    $power.OnAcPower,
                    $power.ChargePercent,
                    [math]::Floor($idleSeconds / 60),
                    $isLow,
                    $suppressUntilReset
                )
                $lastLoggedState = $state
            }

            if (-not $isLow -or $suppressUntilReset) {
                $fallbackSeconds = [math]::Max(900, $CheckSeconds)
                $signalIndex = [CodexAutoShutdown.PowerEventWatcher]::WaitWithStop(
                    $watcher,
                    [TimeSpan]::FromSeconds($fallbackSeconds),
                    $stopSignal
                )
                if ($signalIndex -eq 0) {
                    Write-Log 'Battery guard received stop request; exiting cleanly.'
                    break
                }
                continue
            }

            $remainingIdleSeconds = ($IdleMinutes * 60) - $idleSeconds
            if ($remainingIdleSeconds -gt 0) {
                $waitMilliseconds = [int](
                    [math]::Max(1000, [math]::Min(($remainingIdleSeconds + 1) * 1000, 300000))
                )
                $signalIndex = [CodexAutoShutdown.PowerEventWatcher]::WaitWithStop(
                    $watcher,
                    [TimeSpan]::FromMilliseconds($waitMilliseconds),
                    $stopSignal
                )
                if ($signalIndex -eq 0) {
                    Write-Log 'Battery guard received stop request; exiting cleanly.'
                    break
                }
                continue
            }

            $reasonText = Get-ShutdownReasonText `
                -Reason 'LowBattery' `
                -IdleForMinutes ([math]::Floor($idleSeconds / 60)) `
                -BatteryPercent $power.ChargePercent
            Write-Log ("Battery guard threshold reached; showing prompt. Charge={0}%; idle={1}m." -f
                $power.ChargePercent,
                [math]::Floor($idleSeconds / 60)
            )
            $promptResult = Show-ShutdownPrompt `
                -Seconds $CountdownSeconds `
                -Reason 'LowBattery' `
                -ReasonText $reasonText `
                -IgnoreInput:$IgnoreInputForTest

            if ($promptResult -eq 'shutdown') {
                $emailSent = Send-ShutdownEmailSafely `
                    -Reason 'LowBattery' `
                    -ReasonText $reasonText `
                    -IdleForMinutes ([math]::Floor($idleSeconds / 60)) `
                    -BatteryPercent $power.ChargePercent `
                    -CutoffTime $CutoffTime
                if (-not $emailSent) {
                    Write-Log 'Battery guard: email failed; continuing with local shutdown.' -Level WARN
                }
                Invoke-NormalShutdown -Reason 'LowBattery'
                return
            }

            Write-Log ("Battery guard prompt ended without shutdown: {0}." -f $promptResult)
            if ($promptResult -eq 'cancelled') {
                $suppressUntilReset = $true
                $lastLoggedState = $null
            }
        }
    }
    finally {
        $watcher.Dispose()
        $stopSignal.Dispose()
        $guardMutex.ReleaseMutex()
        $guardMutex.Dispose()
    }
}

try {
    if (-not $Status) {
        Hide-ConsoleWindow
    }

    if ($SendTestEmail) {
        $sent = Send-ShutdownEmailSafely `
            -Reason 'Test' `
            -ReasonText 'This is a SYSTEM account test of the unattended shutdown notification.' `
            -IdleForMinutes 0 `
            -CutoffTime $CutoffTime
        if (-not $sent) {
            exit 1
        }
        exit 0
    }

    if ($KeepAwakeGuard) {
        Invoke-KeepAwakeGuard `
            -Start (ConvertTo-ClockTime -Value $StartTime -Name 'StartTime') `
            -Cutoff (ConvertTo-ClockTime -Value $CutoffTime -Name 'CutoffTime') `
            -CheckSeconds $CheckSeconds
        exit 0
    }

    if ($SystemCutoffGuard) {
        Invoke-SystemShutdownGuard `
            -Start (ConvertTo-ClockTime -Value $StartTime -Name 'StartTime') `
            -Cutoff (ConvertTo-ClockTime -Value $CutoffTime -Name 'CutoffTime') `
            -PromptSeconds $CutoffPromptSeconds `
            -ReserveSeconds $ShutdownReserveSeconds `
            -CheckSeconds $CheckSeconds `
            -Reason 'Cutoff'
        exit 0
    }

    if ($BatteryGuard) {
        Invoke-BatteryGuard `
            -ThresholdPercent $LowBatteryPercent `
            -IdleMinutes $IdleMinutes `
            -CountdownSeconds $CountdownSeconds `
            -CheckSeconds $CheckSeconds
        exit 0
    }

    $snapshot = Get-StatusSnapshot
    if (-not $MonitorOnly -and
        ($ScheduledCutoffCatchUp -or $ScheduledStartCatchUp)) {
        $catchUpSchedule = Resolve-CutoffCatchUpSchedule `
            -Now (Get-Date) `
            -Start (ConvertTo-ClockTime -Value $StartTime -Name 'StartTime') `
            -Cutoff (ConvertTo-ClockTime -Value $CutoffTime -Name 'CutoffTime')
        if (-not $catchUpSchedule) {
            Write-Log 'Scheduled catch-up started after the evening window; no action.'
            exit 0
        }
        $snapshot.Schedule = [pscustomobject]@{
            StartAt = $catchUpSchedule.StartAt
            CutoffAt = $catchUpSchedule.CutoffAt
            CutoffPromptAt = $catchUpSchedule.CutoffAt.AddSeconds(-$CutoffPromptSeconds)
        }
        $snapshot.IsInEveningWindow = $true
    }
    $emailConfig = Get-EmailConfiguration
    $emailStatus = Test-EmailConfigurationStatus -Configuration $emailConfig

    if ($Status) {
        [pscustomobject]@{
            CurrentTime = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            MonitorStart = $snapshot.Schedule.StartAt.ToString('yyyy-MM-dd HH:mm:ss')
            Cutoff = $snapshot.Schedule.CutoffAt.ToString('yyyy-MM-dd HH:mm:ss')
            CutoffPromptAt = $snapshot.Schedule.CutoffPromptAt.ToString('yyyy-MM-dd HH:mm:ss')
            IsInEveningWindow = $snapshot.IsInEveningWindow
            IdleMinutes = $snapshot.IdleMinutes
            IdleThresholdMinutes = $IdleMinutes
            YouAreUsingRemote = $snapshot.YouAreUsingRemote
            WouldShutDownForRemoteAt = $snapshot.Schedule.CutoffPromptAt.ToString('yyyy-MM-dd HH:mm:ss')
            WouldShutDownForIdleWhenIdleMinutesReaches = $IdleMinutes
            RemoteReasons = $snapshot.Remote.Reasons
            RemoteToolInstalled = $snapshot.RemoteToolInstalled
            RemoteProcesses = $snapshot.Remote.InstalledRemoteTools
            RemoteServicesRunning = $snapshot.Remote.RunningRemoteServices
            RemoteProbeSucceeded = $snapshot.Remote.ProbeSucceeded
            RemoteProbeErrors = $snapshot.Remote.ProbeErrors
            HasBattery = $snapshot.Power.HasBattery
            OnAcPower = $snapshot.Power.OnAcPower
            BatteryPercent = $snapshot.Power.ChargePercent
            LowBatteryThreshold = $LowBatteryPercent
            LowBatteryCondition = (
                $snapshot.Power.HasBattery -and
                -not $snapshot.Power.OnAcPower -and
                $snapshot.Power.ChargePercent -lt $LowBatteryPercent -and
                $snapshot.RealIdleSeconds -ge ($IdleMinutes * 60)
            )
            Email = $emailStatus
            Elevated = ([Security.Principal.WindowsPrincipal]::new(
                [Security.Principal.WindowsIdentity]::GetCurrent()
            )).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            User = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        } | Format-List
        exit 0
    }

    if ($DryRun -and -not $TestPopup) {
        $remote = $snapshot.Remote
        $inEveningWindow = $snapshot.IsInEveningWindow
        $pastCutoffPrompt = (Get-Date) -ge $snapshot.Schedule.CutoffPromptAt
        $batteryDue = (
            $snapshot.Power.HasBattery -and
            -not $snapshot.Power.OnAcPower -and
            $snapshot.Power.ChargePercent -lt $LowBatteryPercent -and
            $snapshot.IdleSeconds -ge ($IdleMinutes * 60)
        )
        $idleDue = $inEveningWindow -and $snapshot.IdleSeconds -ge ($IdleMinutes * 60)
        Write-Log ("Dry-run completed without a shutdown or popup. Remote={0}; detail={1}; isolated={2}." -f
            $remote.IsRemote,
            $remote.Reasons,
            (-not $remote.IsRemote)
        )
        [pscustomobject]@{
            Remote = $remote.IsRemote
            RemoteReason = $remote.Reasons
            InEveningWindow = $inEveningWindow
            PastCutoffPrompt = $pastCutoffPrompt
            LowBatteryRuleMatches = (
                $snapshot.Power.HasBattery -and
                -not $snapshot.Power.OnAcPower -and
                $snapshot.Power.ChargePercent -lt $LowBatteryPercent
            )
            IdleRuleMatches = $snapshot.IdleSeconds -ge ($IdleMinutes * 60)
            LowBatteryCondition = $batteryDue
            IdleCondition = $idleDue
            SelectedReason = if ($MonitorOnly) {
                if ($batteryDue) { 'LowBattery' } else { 'None (battery condition not met)' }
            }
            elseif ($batteryDue) {
                'LowBattery'
            }
            elseif ($remote.IsRemote) {
                'Remote (final cutoff prompt)'
            }
            elseif (-not $inEveningWindow) {
                'None (outside evening window)'
            }
            elseif ($pastCutoffPrompt) {
                'Cutoff'
            }
            elseif ($batteryDue) {
                'LowBattery'
            }
            elseif ($idleDue) {
                'Idle'
            }
            else {
                'None before 22:56'
            }
            Power = ('AC={0}; charge={1}%' -f $snapshot.Power.OnAcPower, $snapshot.Power.ChargePercent)
            DryRun = $true
        } | Format-List
        exit 0
    }

    if ($TestPopup) {
        $reasonText = Get-ShutdownReasonText `
            -Reason 'Idle' `
            -IdleForMinutes ([math]::Max($IdleMinutes, $snapshot.IdleMinutes)) `
            -CutoffTime $CutoffTime
        $result = Show-ShutdownPrompt `
            -Seconds $CountdownSeconds `
            -Reason 'Idle' `
            -ReasonText $reasonText `
            -IsTest `
            -IgnoreInput:$IgnoreInputForTest
        Write-Log ("Popup test result: {0}." -f $result)
        if ($result -eq 'shutdown') {
            $sent = Send-ShutdownEmailSafely `
                -Reason 'Test' `
                -ReasonText 'Popup test completed without requesting a real shutdown.' `
                -IdleForMinutes $snapshot.IdleMinutes `
                -CutoffTime $CutoffTime
            if (-not $sent) {
                exit 1
            }
        }
        exit 0
    }

    if ($SelfTest) {
        $results = [System.Collections.Generic.List[object]]::new()

        function Assert-Test {
            param(
                [string]$Name,
                [bool]$Condition,
                [string]$Detail
            )
            $results.Add([pscustomobject]@{
                Test = $Name
                Passed = $Condition
                Detail = $Detail
            })
        }

        $now = [datetime]::new(2026, 12, 4, 21, 0, 0)
        $start = [timespan]::FromHours(22)
        $cutoff = [timespan]::new(22, 58, 0)
        Assert-Test 'Cutoff shutdown delay' ((Get-CutoffShutdownDelay -Now ([datetime]::new(2026, 12, 4, 22, 56, 20)) -CutoffAt ([datetime]::new(2026, 12, 4, 22, 58, 0))) -eq 98) 'A 22:56:20 decision must schedule shutdown for 22:57:58.'
        Assert-Test 'Late decision keeps minimum delay' ((Get-CutoffShutdownDelay -Now ([datetime]::new(2026, 12, 4, 22, 58, 0)) -CutoffAt ([datetime]::new(2026, 12, 4, 22, 58, 0))) -eq 5) 'A decision at the cutoff must keep a short valid delay.'

        $schedule = Resolve-EveningSchedule -Now $now -Start $start -Cutoff $cutoff -PromptSeconds 120
        Assert-Test 'Evening schedule before start' ($schedule.StartAt -eq $now.Date.AddHours(22)) 'Start must be today 22:00.'
        Assert-Test 'Cutoff prompt time' ($schedule.CutoffPromptAt -eq $now.Date.AddHours(22).AddMinutes(56)) 'Prompt must be 22:56.'
        Assert-Test 'Before-start window is inactive' ($now -lt $schedule.StartAt) '21:00 must remain outside the evening window.'

        $inWindow = [datetime]::new(2026, 12, 4, 22, 30, 0)
        $inWindowSchedule = Resolve-EveningSchedule -Now $inWindow -Start $start -Cutoff $cutoff -PromptSeconds 120
        Assert-Test 'In-window schedule does not roll' ($inWindowSchedule.StartAt -eq $inWindow.Date.AddHours(22) -and $inWindowSchedule.CutoffAt -eq $inWindow.Date.AddHours(22).AddMinutes(58)) '22:30 must stay in today''s window.'

        $remoteProof = Get-RemoteSessionState
        Assert-Test 'Remote probe completes' ([bool]$remoteProof.ProbeSucceeded -or [bool]$remoteProof.IsRemote) $remoteProof.ProbeErrors

        $afterCutoff = [datetime]::new(2026, 12, 4, 23, 10, 0)
        $nextSchedule = Resolve-EveningSchedule -Now $afterCutoff -Start $start -Cutoff $cutoff -PromptSeconds 120
        Assert-Test 'Evening schedule after cutoff' ($nextSchedule.StartAt -eq $afterCutoff.Date.AddDays(1).AddHours(22)) 'Start must roll to tomorrow.'

        $beforeCatchUpWindow = [datetime]::new(2026, 12, 4, 21, 59, 0)
        Assert-Test 'Catch-up rejects before start' ($null -eq (Resolve-CutoffCatchUpSchedule -Now $beforeCatchUpWindow -Start $start -Cutoff $cutoff)) '21:59 must not start a catch-up monitor.'

        $insideCatchUpWindow = [datetime]::new(2026, 12, 4, 22, 30, 0)
        $catchUp = Resolve-CutoffCatchUpSchedule -Now $insideCatchUpWindow -Start $start -Cutoff $cutoff
        Assert-Test 'Catch-up accepts inside window' ($null -ne $catchUp -and $catchUp.CutoffAt -eq $insideCatchUpWindow.Date.AddHours(22).AddMinutes(58)) '22:30 must catch up to the same evening cutoff.'

        $atCutoff = [datetime]::new(2026, 12, 4, 22, 58, 0)
        Assert-Test 'Catch-up rejects at cutoff' ($null -eq (Resolve-CutoffCatchUpSchedule -Now $atCutoff -Start $start -Cutoff $cutoff)) '22:58 must not start a late catch-up monitor.'

        $powerState = Get-PowerState
        Assert-Test 'Battery query' ($null -ne $powerState.HasBattery) 'Battery state must be readable.'

        $idleSeconds = Get-IdleSeconds
        Assert-Test 'Keyboard/mouse idle units' (
            [CodexAutoShutdown.LastInput]::ConvertMillisecondsToSeconds(60000) -eq 60 -and
            $idleSeconds -ge 0
        ) 'Idle milliseconds must be converted to seconds.'

        $loggedOn = Test-InteractiveUserLoggedOn
        $sessionIdentity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $isSystemIdentity = $sessionIdentity -eq 'NT AUTHORITY\SYSTEM'
        Assert-Test 'Interactive session query' ($loggedOn -eq $true -or $isSystemIdentity) 'The session query must be callable from user and SYSTEM tasks.'

        $guardStart = $start
        $guardCutoff = $cutoff
        $guardBefore = Resolve-SystemGuardDecision `
            -Now ([datetime]::new(2026, 12, 4, 21, 59, 0)) `
            -Start $guardStart `
            -Cutoff $guardCutoff `
            -PromptSeconds 120 `
            -UserLoggedOn $false `
            -Cancelled $false
        Assert-Test 'SYSTEM guard waits outside window' ($guardBefore.Action -eq 'OutsideWindow') 'The unattended guard must do nothing before 22:00.'

        $guardWait = Resolve-SystemGuardDecision `
            -Now ([datetime]::new(2026, 12, 4, 22, 30, 0)) `
            -Start $guardStart `
            -Cutoff $guardCutoff `
            -PromptSeconds 120 `
            -UserLoggedOn $false `
            -Cancelled $false
        Assert-Test 'SYSTEM guard waits for 22:56' ($guardWait.Action -eq 'Wait') 'The unattended guard must not shut down before the cutoff prompt.'

        $guardPresent = Resolve-SystemGuardDecision `
            -Now ([datetime]::new(2026, 12, 4, 22, 57, 0)) `
            -Start $guardStart `
            -Cutoff $guardCutoff `
            -PromptSeconds 120 `
            -UserLoggedOn $true `
            -Cancelled $false
        Assert-Test 'SYSTEM guard yields to logged-on user' ($guardPresent.Action -eq 'UserPresent') 'A logged-on user must receive the cancellable prompt.'

        $guardCancelled = Resolve-SystemGuardDecision `
            -Now ([datetime]::new(2026, 12, 4, 22, 57, 0)) `
            -Start $guardStart `
            -Cutoff $guardCutoff `
            -PromptSeconds 120 `
            -UserLoggedOn $false `
            -Cancelled $true
        Assert-Test 'SYSTEM guard honors cancellation' ($guardCancelled.Action -eq 'Cancelled') 'An evening cancellation must prevent the SYSTEM fallback prompt.'

        $guardShutdown = Resolve-SystemGuardDecision `
            -Now ([datetime]::new(2026, 12, 4, 22, 57, 0)) `
            -Start $guardStart `
            -Cutoff $guardCutoff `
            -PromptSeconds 120 `
            -UserLoggedOn $false `
            -Cancelled $false
        Assert-Test 'SYSTEM guard shuts down login screen' ($guardShutdown.Action -eq 'Shutdown') 'The login screen must shut down before the network cutoff.'

        $secretPath = Get-MachineDpapiFilePath
        $selfTestValue = 'PowerGuard-DPAPI-SelfTest'
        $machineSecretBackup = $null
        $machineSecretExisted = Test-Path -LiteralPath $secretPath -PathType Leaf
        try {
            if ($machineSecretExisted -and
                $null -eq ($machineSecretBackup = Get-MachineEmailPassword -FilePath $secretPath)) {
                throw 'Existing machine secret could not be decrypted; refusing to overwrite it during self-test.'
            }
            Save-MachineEmailPassword -Password $selfTestValue -FilePath $secretPath
            $roundTrip = Get-MachineEmailPassword -FilePath $secretPath
            Assert-Test 'Machine DPAPI round trip' ($roundTrip -eq $selfTestValue) 'SYSTEM shutdown guard must be able to read the encrypted SMTP secret.'
        }
        finally {
            if ($machineSecretBackup) {
                Save-MachineEmailPassword -Password $machineSecretBackup -FilePath $secretPath
            }
            elseif (-not $machineSecretExisted -and (Test-Path -LiteralPath $secretPath -PathType Leaf)) {
                Remove-Item -LiteralPath $secretPath -Force
            }
        }

        Write-Log 'Self-test started.'
        $results | Format-Table -AutoSize
        if (@($results | Where-Object { -not $_.Passed }).Count -gt 0) {
            Write-Log 'Self-test failed.' -Level ERROR
            exit 1
        }
        Write-Log 'Self-test passed.'
        exit 0
    }

    $monitor = [Threading.Mutex]::new($false, $monitorMutexName)
    $hasMonitorMutex = $false
    try {
        $hasMonitorMutex = $monitor.WaitOne(0)
        if (-not $hasMonitorMutex) {
            if (-not $MonitorOnly -and (Get-Date) -ge $snapshot.Schedule.CutoffAt.AddSeconds(-10)) {
                Write-Log 'Monitor is still active at the cutoff; the active monitor retains responsibility for the prompt.' -Level WARN
            }
            else {
                Write-Log 'Another shutdown monitor is already active; no action.'
            }
            exit 0
        }

        if (-not $MonitorOnly -and -not $snapshot.IsInEveningWindow -and
            -not ($ScheduledCutoffCatchUp -and (Get-Date) -lt $snapshot.Schedule.CutoffAt)) {
            Write-Log ("Outside the evening monitoring window ({0:HH:mm}-{1:HH:mm}); no action." -f
                $snapshot.Schedule.StartAt,
                $snapshot.Schedule.CutoffAt
            )
            exit 0
        }

        if (-not $MonitorOnly -and (Test-ShutdownCancelMarker -CutoffAt $snapshot.Schedule.CutoffAt)) {
            Write-Log 'This evening shutdown was already cancelled by the user; no action.'
            exit 0
        }

        if ($MonitorOnly) {
            $batteryCondition = (
                $snapshot.Power.HasBattery -and
                -not $snapshot.Power.OnAcPower -and
                $snapshot.Power.ChargePercent -lt $LowBatteryPercent -and
                $snapshot.IdleSeconds -ge ($IdleMinutes * 60)
            )
            if (-not $batteryCondition) {
                if (-not $snapshot.Power.HasBattery -or $snapshot.Power.OnAcPower) {
                    Write-Log ("Battery guard: no action; on AC power={0}; battery={1}." -f $snapshot.Power.OnAcPower, $snapshot.Power.HasBattery)
                    exit 0
                }
                if ($snapshot.Power.ChargePercent -ge $LowBatteryPercent) {
                    Write-Log ("Battery guard: no action; charge {0}% is not below {1}%." -f $snapshot.Power.ChargePercent, $LowBatteryPercent)
                    exit 0
                }
                Write-Log ("Battery guard: charge {0}% and unplugged, but idle is only {1}m (needs {2}m)." -f $snapshot.Power.ChargePercent, $snapshot.IdleMinutes, $IdleMinutes)
                exit 0
            }
        }

        Write-Log -Message (
            "Monitor started; start={0:HH:mm}; cutoff={1:HH:mm}; idle threshold={2}m; remote={3}; battery={4}%/{5}." -f
            $snapshot.Schedule.StartAt,
            $snapshot.Schedule.CutoffAt,
            $IdleMinutes,
            $snapshot.YouAreUsingRemote,
            $(if ($null -ne $snapshot.Power.ChargePercent) { $snapshot.Power.ChargePercent } else { 'n/a' }),
            $(if ($snapshot.Power.OnAcPower) { 'AC' } else { 'battery' })
        )

        if ($MonitorOnly) {
            $reason = 'LowBattery'
            $reasonText = Get-ShutdownReasonText `
                -Reason $reason `
                -IdleForMinutes $snapshot.IdleMinutes `
                -BatteryPercent $snapshot.Power.ChargePercent `
                -CutoffTime $CutoffTime
            $promptSeconds = $CountdownSeconds
        }
        elseif ($DryRun) {
            $reason = 'DryRun'
            $reasonText = 'Simulation only.'
            $promptSeconds = $CountdownSeconds
        }
        elseif ($TestPopup) {
            $reason = 'Idle'
            $reasonText = Get-ShutdownReasonText `
                -Reason $reason `
                -IdleForMinutes $IdleMinutes `
                -CutoffTime $CutoffTime
            $promptSeconds = $CountdownSeconds
        }
        else {
            $previousProcessSnapshot = $snapshot.Remote.ProcessSnapshot
            $previousSampleAt = $snapshot.Remote.SampleAt
            $stickyRemoteUntil = $null
            $power = $snapshot.Power
            $remote = $snapshot.Remote
            $idleForMinutes = $snapshot.IdleMinutes
            $reason = $null

            if ($power.HasBattery -and
                -not $power.OnAcPower -and
                $power.ChargePercent -lt $LowBatteryPercent -and
                $snapshot.IdleSeconds -ge ($IdleMinutes * 60)) {
                $reason = 'LowBattery'
                $reasonText = Get-ShutdownReasonText `
                    -Reason $reason `
                    -IdleForMinutes $snapshot.IdleMinutes `
                    -BatteryPercent $power.ChargePercent `
                    -CutoffTime $CutoffTime
                $promptSeconds = $CountdownSeconds
            }

            while (-not $reason -and (Get-Date) -lt $snapshot.Schedule.CutoffAt) {
                $now = Get-Date
                $idleSeconds = Get-IdleSeconds
                $remote = Get-RemoteSessionState `
                    -PreviousProcessSnapshot $previousProcessSnapshot `
                    -PreviousSampleAt $previousSampleAt `
                    -StickyRemoteUntil $stickyRemoteUntil
                $previousProcessSnapshot = $remote.ProcessSnapshot
                $previousSampleAt = $remote.SampleAt
                $power = Get-PowerState

                $lowBatteryDue = (
                    $power.HasBattery -and
                    -not $power.OnAcPower -and
                    $power.ChargePercent -lt $LowBatteryPercent -and
                    $idleSeconds -ge ($IdleMinutes * 60)
                )

                if ($lowBatteryDue) {
                    $reason = 'LowBattery'
                    $reasonText = Get-ShutdownReasonText `
                        -Reason $reason `
                        -IdleForMinutes ([math]::Floor($idleSeconds / 60)) `
                        -BatteryPercent $power.ChargePercent `
                        -CutoffTime $CutoffTime
                    $promptSeconds = $CountdownSeconds
                    $idleForMinutes = [math]::Floor($idleSeconds / 60)
                    Write-Log ("Low battery condition met before remote cutoff: {0}%, idle {1}m." -f $power.ChargePercent, [math]::Floor($idleSeconds / 60))
                    break
                }

                if ($remote.IsRemote) {
                    $stickyRemoteUntil = $now.AddMinutes(3)

                    if ($now -lt $snapshot.Schedule.CutoffPromptAt) {
                        $sleepSeconds = [int][math]::Max(
                            1,
                            [math]::Min(
                                $CheckSeconds,
                                [math]::Ceiling(($snapshot.Schedule.CutoffPromptAt - $now).TotalSeconds)
                            )
                        )
                        Start-Sleep -Seconds $sleepSeconds
                        continue
                    }

                    $reason = 'Remote'
                    $reasonText = Get-ShutdownReasonText `
                        -Reason $reason `
                        -IdleForMinutes ([math]::Floor($idleSeconds / 60)) `
                        -RemoteDetail $remote.Reasons `
                        -CutoffTime $CutoffTime
                    $promptSeconds = [int][math]::Max(
                        5,
                        [math]::Ceiling(($snapshot.Schedule.CutoffAt - $now).TotalSeconds) - $ShutdownReserveSeconds
                    )
                    $idleForMinutes = [math]::Floor($idleSeconds / 60)
                    break
                }
                if ($idleSeconds -ge ($IdleMinutes * 60)) {
                    $reason = 'Idle'
                    $reasonText = Get-ShutdownReasonText `
                        -Reason $reason `
                        -IdleForMinutes ([math]::Floor($idleSeconds / 60)) `
                        -CutoffTime $CutoffTime
                    $promptSeconds = $CountdownSeconds
                    $idleForMinutes = [math]::Floor($idleSeconds / 60)
                    break
                }
                if ($now -ge $snapshot.Schedule.CutoffPromptAt) {
                    $reason = 'Cutoff'
                    $reasonText = (
                        "校园网将在 23:00 断网，电脑将在 {0} 前正常关机。`r`n`r`n" +
                        "系统会先请求正在运行的软件保存并关闭。如仍需使用，请点击下方按钮取消本次关机。"
                    ) -f $CutoffTime
                    $promptSeconds = [int][math]::Max(
                        5,
                        [math]::Ceiling(($snapshot.Schedule.CutoffAt - $now).TotalSeconds) - $ShutdownReserveSeconds
                    )
                    Write-Log ("Final cutoff window reached; prompting with {0}s remaining." -f $promptSeconds)
                    break
                }

                $sleepSeconds = [int][math]::Max(
                    1,
                    [math]::Min(
                        $CheckSeconds,
                        [math]::Ceiling(($snapshot.Schedule.CutoffPromptAt - $now).TotalSeconds)
                    )
                )
                Start-Sleep -Seconds $sleepSeconds
            }
        }

        $finalIdleMinutes = if ($MonitorOnly) {
            $snapshot.IdleMinutes
        }
        else {
            $idleForMinutes
        }
        $finalBatteryPercent = if ($MonitorOnly) {
            $snapshot.Power.ChargePercent
        }
        elseif ($null -ne $power.ChargePercent) {
            $power.ChargePercent
        }
        else {
            0
        }

        if ($DryRun) {
            Write-Log ("Dry run: shutdown path selected. Reason={0}; idle={1}m; battery={2}%; remote={3}." -f
                $reason,
                $finalIdleMinutes,
                $finalBatteryPercent,
                $(if ($MonitorOnly) { $false } else { $remote.IsRemote })
            )
            exit 0
        }

        Write-Log ("Showing shutdown prompt. Reason={0}; countdown={1}s." -f $reason, $promptSeconds)
        $promptResult = Show-ShutdownPrompt `
            -Seconds $promptSeconds `
            -Reason $reason `
            -ReasonText $reasonText `
            -IgnoreInput:$IgnoreInputForTest

        if ($promptResult -eq 'cancelled') {
            if (-not $MonitorOnly -and $reason -ne 'LowBattery') {
                Set-ShutdownCancelMarker -CutoffAt $snapshot.Schedule.CutoffAt
            }
            Write-Log ("Shutdown cancelled by user. Reason={0}." -f $reason)
            exit 0
        }
        if ($promptResult -eq 'input') {
            Write-Log ("Shutdown cancelled because keyboard or mouse input resumed. Reason={0}." -f $reason)
            exit 0
        }
        if ($promptResult -ne 'shutdown') {
            Write-Log ("Prompt closed without an explicit shutdown decision: {0}." -f $promptResult) -Level WARN
            exit 0
        }

        $shutdownDelaySeconds = 5
        $shutdownScheduled = $false
        if ($reason -in @('Remote', 'Cutoff')) {
            $shutdownDelaySeconds = Get-CutoffShutdownDelay `
                -Now (Get-Date) `
                -CutoffAt $snapshot.Schedule.CutoffAt
            Write-Log ("Scheduling shutdown at the cutoff; delay={0}s." -f $shutdownDelaySeconds)
            Invoke-NormalShutdown -Reason $reason -DelaySeconds $shutdownDelaySeconds
            $shutdownScheduled = $true
        }

        $emailSent = Send-ShutdownEmailSafely `
            -Reason $reason `
            -ReasonText $reasonText `
            -IdleForMinutes $finalIdleMinutes `
            -RemoteDetail $(if ($MonitorOnly) { '' } else { $remote.Reasons }) `
            -BatteryPercent $finalBatteryPercent `
            -CutoffTime $CutoffTime
        if (-not $emailSent) {
            Write-Log 'Continuing with local shutdown despite email failure.' -Level WARN
        }

        if (-not $shutdownScheduled) {
            Invoke-NormalShutdown -Reason $reason -DelaySeconds $shutdownDelaySeconds
        }
    }
    finally {
        if ($hasMonitorMutex) {
            $monitor.ReleaseMutex()
        }
        $monitor.Dispose()
    }
}
catch {
    try {
        Write-Log ("ERROR: {0}" -f $_.Exception.Message) -Level ERROR
    }
    catch {
        # Logging failure must not hide the original error.
    }
    Write-Error $_.Exception.Message
    exit 1
}
