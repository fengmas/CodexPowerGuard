[CmdletBinding()]
param(
    [string]$Root = (Join-Path $env:ProgramData 'PowerGuard'),
    [switch]$Status,
    [switch]$TestMode,
    [switch]$SimulateEligible,
    [ValidateRange(3, 600)]
    [int]$CountdownSecondsOverride = 0,
    [switch]$Diagnostic
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force

$paths = Get-PowerGuardPaths -Root $Root
$mutex = [Threading.Mutex]::new($false, 'Local\PowerGuard.IdleShutdown')
$hasMutex = $false

try {
    Initialize-PowerGuardState -Paths $paths
    $config = Get-PowerGuardConfig -Paths $paths
    $shutdown = $config.Shutdown
    $start = ConvertTo-PowerGuardClockTime -Value ([string]$shutdown.StartTime) -Name 'Shutdown.StartTime'
    $end = ConvertTo-PowerGuardClockTime -Value ([string]$shutdown.EndTime) -Name 'Shutdown.EndTime'
    $now = Get-Date
    $idleSeconds = Get-PowerGuardIdleSeconds
    $idleMinutes = [math]::Floor($idleSeconds / 60)
    $inWindow = Test-PowerGuardTimeWindow -Now $now.TimeOfDay -Start $start -End $end
    $eligible = ($inWindow -and $idleSeconds -ge ([int]$shutdown.IdleMinutes * 60))
    if ($SimulateEligible) {
        $eligible = $true
        $idleMinutes = [math]::Max($idleMinutes, [int]$shutdown.IdleMinutes)
    }

    if ($Status -or $Diagnostic) {
        $state = Get-Content -LiteralPath $paths.RuntimeState -Raw -ErrorAction SilentlyContinue |
            ConvertFrom-Json -ErrorAction SilentlyContinue
        [pscustomobject]@{
            CurrentTime       = $now.ToString('yyyy-MM-dd HH:mm:ss zzz')
            Window            = '{0}-{1}' -f $shutdown.StartTime, $shutdown.EndTime
            InWindow          = $inWindow
            IdleMinutes       = $idleMinutes
            IdleThreshold     = [int]$shutdown.IdleMinutes
            CountdownSeconds  = [int]$shutdown.CountdownSeconds
            Eligible          = $eligible
            TestMode          = $TestMode.IsPresent
            LastBootTime      = if ($state) { $state.BootTime } else { $null }
            LastMailMessageId = if ($state) { $state.MailMessageId } else { $null }
            LogPath           = $paths.Log
        } | Format-List
        exit 0
    }

    if (-not $eligible) {
        Write-PowerGuardLog -Paths $paths -Message ("Shutdown check: inWindow={0}; idle={1}m; threshold={2}m; no action." -f $inWindow, $idleMinutes, $shutdown.IdleMinutes)
        exit 0
    }

    $hasMutex = $mutex.WaitOne(0)
    if (-not $hasMutex) {
        Write-PowerGuardLog -Paths $paths -Message 'Another shutdown prompt is active; skipping.'
        exit 0
    }

    Write-PowerGuardLog -Paths $paths -Message ("Shutdown eligible: idle={0}m; window={1}-{2}; testMode={3}." -f $idleMinutes, $shutdown.StartTime, $shutdown.EndTime, $TestMode.IsPresent)

    if (-not $TestMode) {
        try {
            $info = Get-PowerGuardBootInfo
            $reason = [pscustomobject]@{
                Kind = 'planned'
                Text = 'Scheduled shutdown after keyboard and mouse inactivity.'
            }
            $body = Format-PowerGuardReport -Info $info -ShutdownReason $reason -Title 'PowerGuard: scheduled shutdown'
            $body += "`r`nIdle time: $idleMinutes minutes`r`nCountdown: $($shutdown.CountdownSeconds) seconds`r`n"
            [void](Send-PowerGuardMailBestEffort -Paths $paths -Config $config -Subject ('PowerGuard: {0} will shut down' -f $info.ComputerName) -BodyText $body -Tag 'pre-shutdown' -Attempts 2)
        }
        catch {
            Write-PowerGuardLog -Paths $paths -Level ERROR -Message "Pre-shutdown report failed; continuing shutdown: $($_.Exception.Message)"
        }
    }

    Hide-PowerGuardConsole
    $promptSeconds = if ($CountdownSecondsOverride -gt 0) { $CountdownSecondsOverride } else { [int]$shutdown.CountdownSeconds }
    $prompt = Show-PowerGuardShutdownPrompt -Seconds $promptSeconds -IdleForMinutes $idleMinutes -IsTest:$TestMode -IgnoreInput:$TestMode
    switch ($prompt) {
        'input' {
            Write-PowerGuardLog -Paths $paths -Message 'Shutdown cancelled because keyboard or mouse input resumed.'
            exit 0
        }
        'cancelled' {
            Write-PowerGuardLog -Paths $paths -Message 'Shutdown cancelled by user.'
            exit 0
        }
        'error' {
            Write-PowerGuardLog -Paths $paths -Level ERROR -Message 'Shutdown prompt failed before its timer completed.'
            exit 1
        }
        'shutdown' {
            if ($TestMode) {
                Write-PowerGuardLog -Paths $paths -Message 'Test mode completed; shutdown was not executed.'
                exit 0
            }

            Write-PowerGuardLog -Paths $paths -Message 'Countdown completed; requesting shutdown.'
            & "$env:SystemRoot\System32\shutdown.exe" /s /t 5 /c 'PowerGuard: automatic shutdown after keyboard and mouse inactivity.'
            if ($LASTEXITCODE -ne 0) {
                throw "shutdown.exe exited with code $LASTEXITCODE."
            }
        }
    }
}
catch {
    try {
        Write-PowerGuardLog -Paths $paths -Level ERROR -Message "Idle shutdown failed: $($_.Exception.Message)"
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
