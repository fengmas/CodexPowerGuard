[CmdletBinding()]
param(
    [string]$TaskName = 'Codex-AutoShutdown-Evening',
    [string]$CutoffTaskName = 'Codex-AutoShutdown-Cutoff',
    [string]$BatteryTaskName = 'Codex-AutoShutdown-Battery',
    [string]$KeepAwakeTaskName = 'Codex-AutoShutdown-KeepAwake',
    [string]$SystemGuardTaskName = 'Codex-AutoShutdown-SystemGuard',
    [string]$StartTime = '22:00',
    [string]$CutoffTime = '22:58',
    [string]$LegacyTaskName = 'Codex-AutoShutdown-AfterMidnight',
    [ValidateRange(30, 600)]
    [int]$CutoffPromptSeconds = 120,
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 60,
    [ValidateRange(1, 100)]
    [int]$LowBatteryPercent = 20,
    [ValidateRange(5, 600)]
    [int]$CountdownSeconds = 60,
    [ValidateRange(5, 60)]
    [int]$CheckSeconds = 15
)

$ErrorActionPreference = 'Stop'

$sourceFiles = @(
    'AutoShutdown.ps1',
    'EmailNotification.ps1',
    'Configure-EmailNotification.ps1',
    'Setup-EmailNotification.ps1',
    'Start-AutoShutdown.vbs',
    'README.md'
)
foreach ($name in $sourceFiles) {
    $path = Join-Path $PSScriptRoot $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing $name beside this installer: $path"
    }

    if ($path -notlike '*.ps1') {
        continue
    }

    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "PowerShell syntax errors in $path`: $($parseErrors[0].Message)"
    }
}

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($currentIdentity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this installer from an elevated PowerShell window.'
}

$start = [datetime]::ParseExact($StartTime, 'HH:mm', [cultureinfo]::InvariantCulture)
$cutoff = [datetime]::ParseExact($CutoffTime, 'HH:mm', [cultureinfo]::InvariantCulture)
if ($start -eq $cutoff) {
    throw 'StartTime and CutoffTime must be different.'
}

$installDir = 'C:\ProgramData\CodexAutoShutdown'
$installedScript = Join-Path $installDir 'AutoShutdown.ps1'
[void](New-Item -ItemType Directory -Path $installDir -Force)
foreach ($name in $sourceFiles) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $installDir $name) -Force
}

$acl = Get-Acl -LiteralPath $installDir
foreach ($identity in @($currentIdentity.Name, 'BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM')) {
    $rule = [Security.AccessControl.FileSystemAccessRule]::new(
        $identity,
        'Modify',
        'ContainerInherit,ObjectInherit',
        'None',
        'Allow'
    )
    [void]$acl.AddAccessRule($rule)
}
Set-Acl -LiteralPath $installDir -AclObject $acl

$emailModule = Join-Path $installDir 'EmailNotification.ps1'
. $emailModule
$machineSecretCreated = Initialize-MachineEmailPassword

function Get-PowerSettingValue {
    param(
        [Parameter(Mandatory)]
        [string]$Subgroup,
        [Parameter(Mandatory)]
        [string]$Setting,
        [Parameter(Mandatory)]
        [bool]$AcPower
    )

    $label = if ($AcPower) {
        '当前交流电源设置索引|Current AC Power Setting Index'
    }
    else {
        '当前直流电源设置索引|Current DC Power Setting Index'
    }
    $line = powercfg.exe /query SCHEME_CURRENT $Subgroup $Setting |
        Select-String -Pattern $label |
        Select-Object -First 1
    if (-not $line) {
        throw "Could not read power setting $Subgroup/$Setting."
    }
    return [int]($line.Line -replace '.*0x', '')
}

$powerStatePath = Join-Path $installDir 'power-state.json'
$powerBaseline = $null
if (Test-Path -LiteralPath $powerStatePath -PathType Leaf) {
    try {
        $powerState = Get-Content -LiteralPath $powerStatePath -Raw | ConvertFrom-Json
        if ($powerState.ManagedBy -ne 'CodexAutoShutdown') {
            throw 'power-state.json was not created by this installer.'
        }
        $powerBaseline = [pscustomobject]@{
            StandbyAcSeconds = [int]$powerState.OriginalStandbyAcSeconds
            StandbyDcSeconds = [int]$powerState.OriginalStandbyDcSeconds
            RtcWakeAc = [int]$powerState.OriginalRtcWakeAc
            RtcWakeDc = [int]$powerState.OriginalRtcWakeDc
        }
    }
    catch {
        throw "Could not read the existing power baseline at $powerStatePath`: $($_.Exception.Message)"
    }
}
else {
    $powerBaseline = [pscustomobject]@{
        StandbyAcSeconds = Get-PowerSettingValue -Subgroup 'SUB_SLEEP' -Setting 'STANDBYIDLE' -AcPower $true
        StandbyDcSeconds = Get-PowerSettingValue -Subgroup 'SUB_SLEEP' -Setting 'STANDBYIDLE' -AcPower $false
        RtcWakeAc = Get-PowerSettingValue -Subgroup 'SUB_SLEEP' -Setting 'RTCWAKE' -AcPower $true
        RtcWakeDc = Get-PowerSettingValue -Subgroup 'SUB_SLEEP' -Setting 'RTCWAKE' -AcPower $false
    }
    [ordered]@{
        ManagedBy = 'CodexAutoShutdown'
        OriginalStandbyAcSeconds = $powerBaseline.StandbyAcSeconds
        OriginalStandbyDcSeconds = $powerBaseline.StandbyDcSeconds
        OriginalRtcWakeAc = $powerBaseline.RtcWakeAc
        OriginalRtcWakeDc = $powerBaseline.RtcWakeDc
        RecordedAt = (Get-Date -Format 'o')
    } | ConvertTo-Json | Set-Content -LiteralPath $powerStatePath -Encoding UTF8
}

$sleepChanged = $false
try {
    & powercfg.exe /change standby-timeout-ac 0
    & powercfg.exe /change standby-timeout-dc 0
    & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_SLEEP UNATTENDSLEEP 0
    & powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_SLEEP UNATTENDSLEEP 0
    & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1
    & powercfg.exe /setdcvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1
    & powercfg.exe /setactive SCHEME_CURRENT
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg failed with exit code $LASTEXITCODE."
    }
    $sleepChanged = ($powerBaseline.StandbyAcSeconds -ne 0 -or $powerBaseline.StandbyDcSeconds -ne 0)
}
catch {
    throw "Could not disable automatic sleep: $($_.Exception.Message)"
}

$powerShellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powerShellPath -PathType Leaf)) {
    throw "Windows PowerShell was not found at $powerShellPath"
}

$wscriptPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
if (-not (Test-Path -LiteralPath $wscriptPath -PathType Leaf)) {
    throw "Windows Script Host was not found at $wscriptPath"
}
$launcherPath = Join-Path $installDir 'Start-AutoShutdown.vbs'

$commonArguments = @(
    '-StartTime'
    ('"{0}"' -f $StartTime)
    '-CutoffTime'
    ('"{0}"' -f $CutoffTime)
    '-CutoffPromptSeconds'
    [string]$CutoffPromptSeconds
    '-IdleMinutes'
    [string]$IdleMinutes
    '-LowBatteryPercent'
    [string]$LowBatteryPercent
    '-CountdownSeconds'
    [string]$CountdownSeconds
    '-CheckSeconds'
    [string]$CheckSeconds
)

$eveningArguments = (('"{0}" ' -f $launcherPath) + (($commonArguments + @('-ScheduledStartCatchUp')) -join ' '))
$batteryArguments = (('"{0}" ' -f $launcherPath) + (($commonArguments + @('-BatteryGuard')) -join ' '))
$cutoffArguments = (('"{0}" ' -f $launcherPath) + (($commonArguments + @('-ScheduledCutoffCatchUp')) -join ' '))
$keepAwakeArguments = (('"{0}" ' -f $launcherPath) + (($commonArguments + @('-KeepAwakeGuard')) -join ' '))
$systemGuardArguments = (('"{0}" ' -f $launcherPath) + (($commonArguments + @('-SystemCutoffGuard')) -join ' '))

$eveningAction = New-ScheduledTaskAction -Execute $wscriptPath -Argument $eveningArguments
$cutoffAction = New-ScheduledTaskAction -Execute $wscriptPath -Argument $cutoffArguments
$keepAwakeAction = New-ScheduledTaskAction -Execute $wscriptPath -Argument $keepAwakeArguments
$systemGuardAction = New-ScheduledTaskAction -Execute $wscriptPath -Argument $systemGuardArguments
$startTrigger = New-ScheduledTaskTrigger -Daily -At $StartTime
$cutoffPromptAt = $cutoff.AddSeconds(-$CutoffPromptSeconds)
$cutoffTrigger = New-ScheduledTaskTrigger -Daily -At $cutoffPromptAt.ToString('HH:mm')
$eveningLogonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentIdentity.Name

$keepAwakeTrigger = New-ScheduledTaskTrigger -Daily -At $StartTime
$systemGuardTrigger = New-ScheduledTaskTrigger -Daily -At $cutoffPromptAt.ToString('HH:mm')

$eveningSettings = New-ScheduledTaskSettingsSet `
    -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2)

$systemSettings = New-ScheduledTaskSettingsSet `
    -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -WakeToRun `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2)

$taskPrincipal = New-ScheduledTaskPrincipal `
    -UserId $currentIdentity.Name `
    -LogonType Interactive `
    -RunLevel Highest

$systemPrincipal = New-ScheduledTaskPrincipal `
    -UserId 'SYSTEM' `
    -LogonType ServiceAccount `
    -RunLevel Highest

$batteryStopEvent = $null
try {
    $batteryStopEvent = [Threading.EventWaitHandle]::OpenExisting('Local\CodexAutoShutdown.BatteryGuardStop')
    $batteryStopEvent.Set() | Out-Null
    Write-Verbose 'Requested a clean stop of the previous battery guard.'
    $deadline = (Get-Date).AddSeconds(8)
    do {
        Start-Sleep -Milliseconds 200
        $existingGuard = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
            Where-Object {
                $_.CommandLine -match 'CodexAutoShutdown\\AutoShutdown\.ps1' -and
                $_.CommandLine -match '-BatteryGuard'
            }
    } while ($existingGuard -and (Get-Date) -lt $deadline)
    if ($existingGuard) {
        Write-Warning 'The previous battery guard did not stop cleanly within 8 seconds.'
    }
}
catch [System.Threading.WaitHandleCannotBeOpenedException] {
    Write-Verbose 'No running battery guard to stop.'
}
finally {
    if ($batteryStopEvent) {
        $batteryStopEvent.Dispose()
    }
}

$account = $currentIdentity.Name
$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Event-driven battery guard: starts once at logon and runs in the background.</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$account</UserId>
    </LogonTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$account</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$wscriptPath</Command>
      <Arguments>$batteryArguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@

try {
    $oldScheduleService = New-Object -ComObject Schedule.Service
    $oldScheduleService.Connect()
    $oldRootFolder = $oldScheduleService.GetFolder('\')
    try {
        $oldBatteryTask = $oldRootFolder.GetTask($BatteryTaskName)
        $oldRootFolder.DeleteTask($BatteryTaskName, 0)
        $deadline = (Get-Date).AddSeconds(8)
        do {
            Start-Sleep -Milliseconds 200
            $instances = $oldBatteryTask.GetInstances(0)
        } while ($instances.Count -gt 0 -and (Get-Date) -lt $deadline)
        if ($instances.Count -gt 0) {
            throw 'The previous battery guard did not exit within 8 seconds.'
        }
    }
    catch {
        if ($_.Exception.HResult -ne -2147024894) {
            throw
        }
    }

Register-ScheduledTask `
    -TaskName $TaskName `
    -Description 'Evening monitor: active remote session, 60-minute keyboard/mouse idle, and the 22:58 network cutoff.' `
    -Action $eveningAction `
    -Trigger @($startTrigger, $eveningLogonTrigger) `
    -Settings $eveningSettings `
    -Principal $taskPrincipal `
    -Force | Out-Null

Register-ScheduledTask `
    -TaskName $KeepAwakeTaskName `
    -Description 'SYSTEM keep-awake guard during the evening cutoff window; permits a wake timer.' `
    -Action $keepAwakeAction `
    -Trigger @($keepAwakeTrigger) `
    -Settings $systemSettings `
    -Principal $systemPrincipal `
    -Force | Out-Null

Register-ScheduledTask `
    -TaskName $SystemGuardTaskName `
    -Description 'SYSTEM fallback at the cutoff when no interactive user is logged on.' `
    -Action $systemGuardAction `
    -Trigger @($systemGuardTrigger) `
    -Settings $systemSettings `
    -Principal $systemPrincipal `
    -Force | Out-Null

Register-ScheduledTask `
    -TaskName $CutoffTaskName `
    -Description 'Final cutoff guard at 22:56; prompts once and shuts down normally before 22:58.' `
    -Action $cutoffAction `
    -Trigger @($cutoffTrigger) `
    -Settings $eveningSettings `
    -Principal $taskPrincipal `
    -Force | Out-Null

Register-ScheduledTask `
    -TaskName $BatteryTaskName `
    -Xml $taskXml `
    -Force | Out-Null

}
finally {
    Write-Verbose 'Battery task replacement finished.'
}

$scheduleService = New-Object -ComObject Schedule.Service
$scheduleService.Connect()
$rootFolder = $scheduleService.GetFolder('\')

if ($LegacyTaskName -and $LegacyTaskName -ne $TaskName) {
    try {
        $legacyTask = $rootFolder.GetTask($LegacyTaskName)
        if ($legacyTask) {
            $rootFolder.DeleteTask($LegacyTaskName, 0)
        }
    }
    catch {
        if ($_.Exception.HResult -ne -2147024894) {
            throw
        }
    }
}

$eveningRegistered = $rootFolder.GetTask($TaskName)
$cutoffRegistered = $rootFolder.GetTask($CutoffTaskName)
$batteryRegistered = $rootFolder.GetTask($BatteryTaskName)
$keepAwakeRegistered = $rootFolder.GetTask($KeepAwakeTaskName)
$systemGuardRegistered = $rootFolder.GetTask($SystemGuardTaskName)
if ($batteryRegistered.State -ne 4) {
    $batteryRegistered.Run($null) | Out-Null
}
$state = switch ($eveningRegistered.State) {
    1 { 'Disabled' }
    2 { 'Queued' }
    3 { 'Ready' }
    4 { 'Running' }
    default { "Unknown ($($eveningRegistered.State))" }
}

[pscustomobject]@{
    TaskName = $eveningRegistered.Name
    State = $state
    CutoffTaskName = $cutoffRegistered.Name
    CutoffTaskState = $cutoffRegistered.State
    User = $currentIdentity.Name
    Schedule = 'Daily monitor starts {0}; cutoff prompt at {1}; shutdown by {2}' -f $StartTime, $cutoffPromptAt.ToString('HH:mm'), $CutoffTime
    RemoteRule = 'Remote control detected: normal shutdown before {0}' -f $CutoffTime
    IdleRule = 'No remote session and keyboard/mouse idle {0} minutes: normal shutdown' -f $IdleMinutes
    BatteryTaskName = $batteryRegistered.Name
    BatteryRule = 'On battery below {0}% and keyboard/mouse idle {1} minutes: normal shutdown' -f $LowBatteryPercent, $IdleMinutes
    KeepAwakeTaskName = $keepAwakeRegistered.Name
    SystemGuardTaskName = $systemGuardRegistered.Name
    LoginScreenRule = 'SYSTEM wake timer and unattended cutoff guard are active before the network cutoff.'
    MachineSecret = $machineSecretCreated
    SleepTimeoutDisabled = $true
    PreviousStandbySeconds = "AC=$($powerBaseline.StandbyAcSeconds); DC=$($powerBaseline.StandbyDcSeconds)"
    PowerStateFile = $powerStatePath
    CountdownSeconds = $CountdownSeconds
    CutoffPromptSeconds = $CutoffPromptSeconds
    EmailConfig = (Join-Path $installDir 'config.json')
    Script = $installedScript
    Log = (Join-Path $installDir 'logs\auto-shutdown.log')
    NextRunTime = $eveningRegistered.NextRunTime
} | Format-List
