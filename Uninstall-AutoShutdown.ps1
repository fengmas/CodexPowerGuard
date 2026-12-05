[CmdletBinding()]
param(
    [string[]]$TaskName = @(
        'Codex-AutoShutdown-Evening',
        'Codex-AutoShutdown-Cutoff',
        'Codex-AutoShutdown-Battery',
        'Codex-AutoShutdown-KeepAwake',
        'Codex-AutoShutdown-SystemGuard',
        'Codex-AutoShutdown-AfterMidnight'
    ),
    [switch]$KeepConfiguration,
    [switch]$KeepPowerSettings
)

$ErrorActionPreference = 'Stop'

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($currentIdentity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this uninstaller from an elevated PowerShell window.'
}

$removedTasks = @()
foreach ($name in $TaskName) {
    $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        $removedTasks += $name
    }
}

$installDir = 'C:\ProgramData\CodexAutoShutdown'
$powerStatePath = Join-Path $installDir 'power-state.json'
$powerSettingsRestored = $false
if (-not $KeepPowerSettings -and (Test-Path -LiteralPath $powerStatePath -PathType Leaf)) {
    try {
        $powerState = Get-Content -LiteralPath $powerStatePath -Raw | ConvertFrom-Json
        if ($powerState.ManagedBy -ne 'CodexAutoShutdown') {
            throw 'power-state.json was not created by CodexAutoShutdown.'
        }
        & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE ([int]$powerState.OriginalStandbyAcSeconds)
        & powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE ([int]$powerState.OriginalStandbyDcSeconds)
        & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE ([int]$powerState.OriginalRtcWakeAc)
        & powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE ([int]$powerState.OriginalRtcWakeDc)
        & powercfg.exe /setactive SCHEME_CURRENT
        if ($LASTEXITCODE -ne 0) {
            throw "powercfg failed with exit code $LASTEXITCODE."
        }
        $powerSettingsRestored = $true
    }
    catch {
        throw "Could not restore the previous power settings: $($_.Exception.Message)"
    }
}

if (-not $KeepConfiguration -and (Test-Path -LiteralPath $installDir)) {
    $resolvedInstallDir = (Resolve-Path -LiteralPath $installDir).Path
    $expectedRoot = [IO.Path]::GetFullPath($installDir)
    if ($resolvedInstallDir -ne $expectedRoot) {
        throw "Refusing to remove unexpected path: $resolvedInstallDir"
    }
    Remove-Item -LiteralPath $resolvedInstallDir -Recurse -Force
}

if ($removedTasks.Count -gt 0) {
    Write-Output ("Removed scheduled tasks: {0}" -f ($removedTasks -join ', '))
}
else {
    Write-Output 'No matching scheduled tasks were registered.'
}

if ($KeepConfiguration) {
    Write-Output "Kept configuration and logs in $installDir"
}
else {
    Write-Output "Removed $installDir"
}

if ($powerSettingsRestored) {
    Write-Output 'Restored the previous automatic sleep and wake-timer settings.'
}
elseif ($KeepPowerSettings) {
    Write-Output 'Kept the current power settings.'
}
