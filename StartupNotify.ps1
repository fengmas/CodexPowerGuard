[CmdletBinding()]
param(
    [string]$Root = 'C:\ProgramData\CodexPowerGuard',
    [switch]$TestMode,
    [ValidateSet('boot', 'wake')]
    [string]$Event = 'boot'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not ('CodexPowerGuard.ConsoleWindow' -as [type])) {
    Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force
}
else {
    Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force
}

$paths = Get-PowerGuardPaths -Root $Root
$mutex = [Threading.Mutex]::new($false, 'Global\CodexPowerGuard.StartupNotify')
$hasMutex = $false

try {
    Initialize-PowerGuardState -Paths $paths
    $hasMutex = $mutex.WaitOne(0)
    if (-not $hasMutex) {
        Write-PowerGuardLog -Paths $paths -Message 'Startup notification already running; skipping duplicate instance.'
        exit 0
    }

    $config = Get-PowerGuardConfig -Paths $paths
    Write-PowerGuardLog -Paths $paths -Message "Notification started; event=$Event; testMode=$($TestMode.IsPresent)."
    [void](Wait-PowerGuardNetwork -Paths $paths -Config $config -TimeoutSeconds $(if ($TestMode) { 20 } else { 90 }))

    $info = Get-PowerGuardBootInfo
    $subjectPrefix = if ($TestMode) { '[TEST] ' } else { '' }
    if ($Event -eq 'wake') {
        $wake = Get-PowerGuardLastWake
        $title = "${subjectPrefix}PowerGuard: $($info.ComputerName) resumed"
        $body = Format-PowerGuardWakeReport -Info $info -Wake $wake -Title $title
    }
    else {
        $shutdownReason = Get-PowerGuardShutdownReason -BootTime $info.BootTime
        $isUnexpected = $shutdownReason.Kind -eq 'unexpected'
        $title = if ($isUnexpected) {
            "${subjectPrefix}PowerGuard: unexpected restart on $($info.ComputerName)"
        }
        else {
            "${subjectPrefix}PowerGuard: $($info.ComputerName) started"
        }
        $body = Format-PowerGuardReport -Info $info -ShutdownReason $shutdownReason -Title $title
    }

    $mailId = Send-PowerGuardMailWithRetry -Paths $paths -Config $config -Subject $title -BodyText $body -Tag $Event
    $state = [ordered]@{
        Version       = 1
        ComputerName  = $info.ComputerName
        BootTime      = $info.BootTime.ToString('o')
        NotifiedAt    = (Get-Date).ToString('o')
        Event         = $Event
        MailMessageId = $mailId
        PublicAddress = $info.PublicAddress
    }
    $stateJson = $state | ConvertTo-Json
    Set-Content -LiteralPath $paths.RuntimeState -Value $stateJson -Encoding UTF8
    Write-PowerGuardLog -Paths $paths -Message "Notification completed; event=$Event; messageId=$mailId."
}
catch {
    try {
        Write-PowerGuardLog -Paths $paths -Level ERROR -Message "Startup notification failed: $($_.Exception.Message)"
    }
    catch {
        # Preserve the original failure.
    }
    Write-Error $_.Exception.Message
    exit 1
}
finally {
    if ($hasMutex) {
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
