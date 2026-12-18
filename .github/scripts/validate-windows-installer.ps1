param(
  [Parameter(Mandatory = $true)][string]$InstallerScript,
  [Parameter(Mandatory = $true)][string]$BuiltInstaller,
  [Parameter(Mandatory = $true)][string]$ResultsDirectory,
  [switch]$Child,
  [ValidateSet("valid", "missing", "malformed", "incorrect")][string]$Scenario
)

$ErrorActionPreference = "Stop"

function Add-ValidationEvent([string]$Name) {
  Add-Content -LiteralPath $env:OPENV360_VALIDATION_EVENTS -Value $Name
}

if ($Child) {
  $sandbox = Join-Path $env:RUNNER_TEMP "openv360-installer-test-$Scenario"
  $env:TEMP = Join-Path $sandbox "Temp"
  $env:LOCALAPPDATA = Join-Path $sandbox "LocalAppData"
  $env:APPDATA = Join-Path $sandbox "AppData"
  New-Item -ItemType Directory -Force $env:TEMP, $env:LOCALAPPDATA, $env:APPDATA | Out-Null

  function Invoke-WebRequest {
    [CmdletBinding()]
    param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing)

    if ($Uri.EndsWith(".sha256")) {
      switch ($env:OPENV360_VALIDATION_SCENARIO) {
        "missing" { throw "simulated missing checksum sidecar" }
        "malformed" { [IO.File]::WriteAllText($OutFile, "not-a-sha256") ; return }
        "incorrect" {
          $hash = $script:ValidationInstallerHash
          $replacement = if ($hash[0] -eq "0") { "1" } else { "0" }
          [IO.File]::WriteAllText($OutFile, $replacement + $hash.Substring(1))
          return
        }
        "valid" { [IO.File]::WriteAllText($OutFile, $script:ValidationInstallerHash) ; return }
      }
    }

    $bytes = [Text.Encoding]::UTF8.GetBytes("synthetic installer payload")
    [IO.File]::WriteAllBytes($OutFile, $bytes)
    $script:ValidationInstallerHash = (Microsoft.PowerShell.Utility\Get-FileHash -Algorithm SHA256 -LiteralPath $OutFile).Hash
  }

  function Get-FileHash {
    [CmdletBinding()]
    param([string]$Algorithm, [string]$Path)
    Add-ValidationEvent "checksum-verified"
    Microsoft.PowerShell.Utility\Get-FileHash -Algorithm $Algorithm -LiteralPath $Path
  }

  $script:ValidationAgentRunning = $true
  function Get-Process {
    [CmdletBinding()]
    param([string]$Name)
    Add-ValidationEvent "existing-agent-checked"
    if ($script:ValidationAgentRunning) {
      return [pscustomobject]@{ ProcessName = $Name; Id = 12345 }
    }
    return $null
  }

  function Stop-Process {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
    process {
      Add-ValidationEvent "existing-agent-stopped"
      $script:ValidationAgentRunning = $false
    }
  }

  function Start-Process {
    [CmdletBinding()]
    param([string]$FilePath, [string[]]$ArgumentList, [switch]$Wait, [switch]$PassThru)
    if ([IO.Path]::GetFileName($FilePath) -like "openv360-setup-*.exe") {
      Add-ValidationEvent "installer-launched"
      $app = Join-Path $env:LOCALAPPDATA "openv360\openv360-agent.exe"
      New-Item -ItemType Directory -Force (Split-Path $app) | Out-Null
      [IO.File]::WriteAllText($app, "synthetic installed agent")
    } else {
      Add-ValidationEvent "agent-started"
      Add-ValidationEvent ("agent-start-args:" + ($ArgumentList -join ","))
    }
    if ($PassThru) { return [pscustomobject]@{ ExitCode = 0; Id = 23456 } }
  }

  function New-ScheduledTaskAction {
    [CmdletBinding()]
    param([string]$Execute, [string]$Argument)
    [pscustomobject]@{ Execute = $Execute; Argument = $Argument }
  }

  function New-ScheduledTaskTrigger {
    [CmdletBinding()]
    param([switch]$AtLogOn, [switch]$Once, [datetime]$At, [timespan]$RepetitionInterval, [timespan]$RepetitionDuration)
    [pscustomobject]@{ AtLogOn = $AtLogOn; Once = $Once }
  }

  function New-ScheduledTaskSettingsSet {
    [CmdletBinding()]
    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, [string]$MultipleInstances)
    [pscustomobject]@{ StartWhenAvailable = $StartWhenAvailable }
  }

  $script:ValidationTaskRegistered = $false
  function Register-ScheduledTask {
    [CmdletBinding()]
    param([string]$TaskName, [string]$Description, $Action, [object[]]$Trigger, $Settings, [switch]$Force)
    if ($TaskName -ne "openv360" -or $Description -notmatch "visible employee activity agent") {
      throw "startup task name or transparency description is incorrect"
    }
    $script:ValidationTaskRegistered = $true
    Add-ValidationEvent "scheduled-task-registered"
  }
  function Get-ScheduledTask {
    [CmdletBinding()]
    param([string]$TaskName)
    if ($TaskName -eq "openv360" -and $script:ValidationTaskRegistered) {
      return [pscustomobject]@{ TaskName = "openv360" }
    }
    return $null
  }

  $script:ValidationInstallerHash = $null
  $global:LASTEXITCODE = 0
  & $InstallerScript -Server "https://validation.invalid" -ReleaseBase "https://validation.invalid/downloads"
  $installerExitCode = $global:LASTEXITCODE
  exit $installerExitCode
}

New-Item -ItemType Directory -Force $ResultsDirectory | Out-Null
$ResultsDirectory = (Resolve-Path -LiteralPath $ResultsDirectory).Path
Start-Transcript -Path (Join-Path $ResultsDirectory "windows-validation.log") -Force | Out-Null
$scenarioResults = [System.Collections.Generic.List[object]]::new()
$validationFailures = [System.Collections.Generic.List[string]]::new()
try {
$childHost = Join-Path $PSHOME "pwsh.exe"

foreach ($case in @("valid", "missing", "malformed", "incorrect")) {
  $eventsPath = Join-Path $ResultsDirectory "$case-events.txt"
  $childLogPath = Join-Path $ResultsDirectory "$case-child.log"
  Remove-Item $eventsPath -Force -ErrorAction SilentlyContinue
  [IO.File]::WriteAllText($eventsPath, "")
  $env:OPENV360_VALIDATION_EVENTS = $eventsPath
  $env:OPENV360_VALIDATION_SCENARIO = $case
  $childExit = -1
  $events = @()
  $caseResult = "passed"
  $caseError = $null
  try {
    & $childHost -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath `
      -Child -Scenario $case `
      -InstallerScript (Resolve-Path $InstallerScript).Path `
      -BuiltInstaller (Resolve-Path $BuiltInstaller).Path `
      -ResultsDirectory (Resolve-Path $ResultsDirectory).Path *> $childLogPath
    $childExit = $LASTEXITCODE
    Get-Content -LiteralPath $childLogPath | ForEach-Object { Write-Host $_ }
    if (Test-Path $eventsPath) { $events = @(Get-Content -LiteralPath $eventsPath) }

    if ($case -eq "valid") {
      if ($childExit -ne 0) { throw "valid checksum scenario exited with $childExit" }
      $verifyAt = [Array]::IndexOf([string[]]$events, "checksum-verified")
      $stopAt = [Array]::IndexOf([string[]]$events, "existing-agent-stopped")
      $installerAt = [Array]::IndexOf([string[]]$events, "installer-launched")
      $taskAt = [Array]::IndexOf([string[]]$events, "scheduled-task-registered")
      $agentAt = [Array]::IndexOf([string[]]$events, "agent-started")
      $argsAt = [Array]::IndexOf([string[]]$events, "agent-start-args:--autostart,--service")
      if (-not ($verifyAt -ge 0 -and $verifyAt -lt $stopAt -and $stopAt -lt $installerAt -and $installerAt -lt $taskAt -and $taskAt -lt $agentAt -and $argsAt -gt $agentAt)) {
        throw "valid scenario did not verify checksum, register the visible startup task, and launch service mode in order: $($events -join ', ')"
      }
    } else {
      if ($childExit -ne 1) { throw "$case checksum scenario exited with $childExit instead of refusing installation" }
      if ($events -contains "existing-agent-stopped" -or $events -contains "installer-launched" -or $events -contains "agent-started") {
        throw "$case checksum scenario affected the installed agent: $($events -join ', ')"
      }
    }
  } catch {
    $caseResult = "failed"
    $caseError = $_.Exception.Message
    $validationFailures.Add("$case checksum scenario: $caseError")
  }
  $scenarioResults.Add([pscustomobject]@{ scenario = $case; exitCode = $childExit; events = $events; log = (Split-Path $childLogPath -Leaf); result = $caseResult; error = $caseError })
  if ($caseResult -eq "passed") { Write-Host "PASS installer checksum scenario: $case" }
  else { Write-Host "FAIL installer checksum scenario: $case — $caseError" }
}

$builtInstallerPath = (Resolve-Path $BuiltInstaller).Path
$install = Start-Process -FilePath $builtInstallerPath -ArgumentList "/S" -Wait -PassThru
if ($install.ExitCode -ne 0) { throw "built NSIS installer exited with $($install.ExitCode)" }
$agentPath = Join-Path $env:LOCALAPPDATA "openv360\openv360-agent.exe"
if (-not (Test-Path $agentPath)) { throw "installer did not create the agent at $agentPath" }

$autoStarted = $false
for ($i = 0; $i -lt 30; $i++) {
  if (Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) { $autoStarted = $true; break }
  Start-Sleep -Seconds 1
}
$launch = $null
if (-not $autoStarted) { $launch = Start-Process -FilePath $agentPath -PassThru }
Start-Sleep -Seconds 10
$running = @(Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue)
if ($running.Count -eq 0) { throw "installed agent did not remain running after startup" }
$scenarioResults.Add([pscustomobject]@{ scenario = "installed-agent-startup"; installerAutoStarted = $autoStarted; runningProcessCount = $running.Count; result = "passed" })
Write-Host "PASS installed agent process startup (automatic=$autoStarted)"

# Mirror the real updater lifecycle: mark the watchdog to stand down before
# terminating the old agent, then run the install/restart command synchronously.
# Without this marker the watchdog correctly interprets the forced stop as a crash.
$agentDataDir = Join-Path $env:APPDATA "org.openv360.agent"
New-Item -ItemType Directory -Force $agentDataDir | Out-Null
$standdownMarker = Join-Path $agentDataDir "standdown"
[IO.File]::WriteAllText($standdownMarker, "Openv360 update in progress")
Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
$updaterResult = [ordered]@{
  scenario = "updater-install-and-temp-cleanup"
  shutdownWaitExitCode = $null
  installerExitCode = $null
  executablePath = $null
  commandExitCode = $null
  cleanupResult = "not-run"
  processStartCommandExitCode = $null
  processStartResult = "not-run"
  guardMarkerSuppression = "not-run"
  harnessTempCleanupResult = "not-run"
  processId = $null
  processPath = $null
  processCommandLine = $null
  result = "failed"
  error = $null
}
$scenarioResults.Add($updaterResult)
$oldAgentStopped = $false
for ($i = 0; $i -lt 30; $i++) {
  if (-not (Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue)) { $oldAgentStopped = $true; break }
  Start-Sleep -Seconds 1
}
if (-not $oldAgentStopped) {
  $updaterResult.error = "existing agent process did not exit before updater test"
  throw $updaterResult.error
}
$guardPath = Join-Path $env:RUNNER_TEMP "openv360-installer-test-valid\LocalAppData\openv360\openv360-guard.ps1"
if (-not (Test-Path $guardPath)) { throw "installer validation did not generate the scheduled-task guard script: $guardPath" }
$updateMarker = Join-Path $env:APPDATA "org.openv360.agent\update-in-progress"
New-Item -ItemType Directory -Force (Split-Path $updateMarker) | Out-Null
[IO.File]::WriteAllText($updateMarker, "validation update in progress")
$guardLog = Join-Path $ResultsDirectory "updater-guard-probe.log"
& $childHost -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $guardPath *> $guardLog
$guardExit = $LASTEXITCODE
if ($guardExit -ne 0) { throw "scheduled-task guard probe exited with $guardExit" }
if (Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) {
  throw "scheduled-task guard launched an agent while the update marker existed"
}
$scenarioResults.Add([pscustomobject]@{ scenario = "updater-guard-pauses-during-update"; exitCode = $guardExit; markerPath = $updateMarker; result = "passed" })
$updaterResult.guardMarkerSuppression = "passed"
$updateDirName = "openv360-update-$([guid]::NewGuid())"
$updateDir = Join-Path $env:TEMP $updateDirName
New-Item -ItemType Directory -Path $updateDir | Out-Null
Copy-Item $builtInstallerPath (Join-Path $updateDir "openv360-setup.exe")
$lifecycleLogPath = Join-Path $env:TEMP "openv360-update.log"
$cmdLogPath = Join-Path $ResultsDirectory "updater-command.log"
Remove-Item $lifecycleLogPath -Force -ErrorAction SilentlyContinue
$command = 'echo updater_started>"%TEMP%\openv360-update.log" & powershell.exe -NoProfile -NonInteractive -Command "$deadline = (Get-Date).AddSeconds(30); while ((Get-Process -Name ''openv360-agent'' -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }; if (Get-Process -Name ''openv360-agent'' -ErrorAction SilentlyContinue) { exit 4 }" & set "SHUTDOWN_WAIT_EXIT=!ERRORLEVEL!" & echo shutdown_wait_exit=!SHUTDOWN_WAIT_EXIT!>>"%TEMP%\openv360-update.log" & if not "!SHUTDOWN_WAIT_EXIT!"=="0" (rmdir /s /q "__UPDATE_DIR__" & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b !SHUTDOWN_WAIT_EXIT!) & "__UPDATE_DIR__\openv360-setup.exe" /S & set "INSTALLER_EXIT=!ERRORLEVEL!" & echo installer_exit=!INSTALLER_EXIT!>>"%TEMP%\openv360-update.log" & echo executable="%LOCALAPPDATA%\openv360\openv360-agent.exe">>"%TEMP%\openv360-update.log" & rmdir /s /q "__UPDATE_DIR__" & if exist "__UPDATE_DIR__" (echo cleanup=failed>>"%TEMP%\openv360-update.log" & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b 2) & echo cleanup=passed>>"%TEMP%\openv360-update.log" & if not "!INSTALLER_EXIT!"=="0" (del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b !INSTALLER_EXIT!) & if not exist "%LOCALAPPDATA%\openv360\openv360-agent.exe" (echo process_start=missing-executable>>"%TEMP%\openv360-update.log" & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b 3) & start "" "%LOCALAPPDATA%\openv360\openv360-agent.exe" --autostart --service & set "START_EXIT=!ERRORLEVEL!" & echo process_start_command_exit=!START_EXIT!>>"%TEMP%\openv360-update.log" & if not "!START_EXIT!"=="0" (echo process_start=failed>>"%TEMP%\openv360-update.log" & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b !START_EXIT!) & powershell.exe -NoProfile -NonInteractive -Command "$deadline = (Get-Date).AddSeconds(30); do { $p = Get-Process -Name ''openv360-agent'' -ErrorAction SilentlyContinue | Select-Object -First 1; if ($p) { break }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline); if (-not $p) { exit 5 }; Add-Content -LiteralPath (Join-Path $env:TEMP ''openv360-update.log'') -Value (''process_start=passed pid='' + $p.Id + '' path='' + $p.Path)" & set "START_WAIT_EXIT=!ERRORLEVEL!" & if not "!START_WAIT_EXIT!"=="0" (echo process_start=failed>>"%TEMP%\openv360-update.log" & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & exit /b !START_WAIT_EXIT!) & del /q "%APPDATA%\org.openv360.agent\update-in-progress" >nul 2>&1 & if exist "%APPDATA%\org.openv360.agent\update-in-progress" (echo update_marker_cleanup=failed>>"%TEMP%\openv360-update.log" & exit /b 6) & echo update_marker_cleanup=passed>>"%TEMP%\openv360-update.log" & exit /b 0'.Replace("__UPDATE_DIR__", $updateDirName)
Push-Location $env:TEMP
try {
  & $env:ComSpec /V:ON /C $command *> $cmdLogPath
  $updaterResult.commandExitCode = $LASTEXITCODE
} finally {
  Pop-Location
}
if (Test-Path $lifecycleLogPath) {
  Copy-Item -LiteralPath $lifecycleLogPath -Destination (Join-Path $ResultsDirectory "updater-lifecycle.log") -Force
  $lifecycle = @(Get-Content -LiteralPath $lifecycleLogPath)
  $record = $lifecycle | Where-Object { $_ -match '^shutdown_wait_exit=' } | Select-Object -First 1
  if ($record -match '^shutdown_wait_exit=(\d+)$') { $updaterResult.shutdownWaitExitCode = [int]$Matches[1] }
  $record = $lifecycle | Where-Object { $_ -match '^installer_exit=' } | Select-Object -First 1
  if ($record -match '^installer_exit=(-?\d+)$') { $updaterResult.installerExitCode = [int]$Matches[1] }
  $record = $lifecycle | Where-Object { $_ -match '^executable=' } | Select-Object -First 1
  if ($record -match '^executable="(.+)"$') { $updaterResult.executablePath = $Matches[1] }
  if ($lifecycle -contains "cleanup=passed") { $updaterResult.cleanupResult = "passed" }
  elseif ($lifecycle -contains "cleanup=failed") { $updaterResult.cleanupResult = "failed" }
  $record = $lifecycle | Where-Object { $_ -match '^process_start_command_exit=' } | Select-Object -First 1
  if ($record -match '^process_start_command_exit=(-?\d+)$') { $updaterResult.processStartCommandExitCode = [int]$Matches[1] }
  if ($lifecycle -contains "process_start=missing-executable") { $updaterResult.processStartResult = "failed: executable missing" }
  if ($lifecycle -match '^process_start=passed ') { $updaterResult.processStartResult = "passed" }
}
if ($updaterResult.commandExitCode -ne 0) { throw "updater cmd.exe returned $($updaterResult.commandExitCode)" }
if ($updaterResult.shutdownWaitExitCode -ne 0) { throw "updater did not observe agent shutdown (exit $($updaterResult.shutdownWaitExitCode))" }
if ($updaterResult.installerExitCode -ne 0) { throw "updater NSIS installer exited with $($updaterResult.installerExitCode)" }
if ($updaterResult.executablePath -ine $agentPath) { throw "updater target path '$($updaterResult.executablePath)' did not match expected '$agentPath'" }
if ($updaterResult.cleanupResult -ne "passed" -or (Test-Path $updateDir)) {
  $updaterResult.cleanupResult = "failed"
  throw "updater temporary directory cleanup failed: $updateDirName"
}
if ($updaterResult.processStartCommandExitCode -ne 0) { throw "updater start command exited with $($updaterResult.processStartCommandExitCode)" }
if ($lifecycle -notcontains "update_marker_cleanup=passed") { throw "updater update marker was not cleaned up" }
if (-not (Test-Path $agentPath)) { throw "updater installer did not leave the agent installed at $agentPath" }
$updatedAgent = $null
for ($i = 0; $i -lt 30; $i++) {
  $updatedAgent = Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue
  if ($updatedAgent) { break }
  Start-Sleep -Seconds 1
}
if (-not $updatedAgent) {
  $updaterResult.processStartResult = "failed: no running agent process"
  throw "updater-installed agent did not start after NSIS completed (installer exit=$($updaterResult.installerExitCode); exe=$($updaterResult.executablePath); cmd exit=$($updaterResult.commandExitCode); cleanup=$($updaterResult.cleanupResult))"
}
$updatedAgent = @($updatedAgent)[0]
$updatedAgentPath = $updatedAgent.Path
$updatedAgentCommandLine = $null
if (-not $updatedAgentPath) {
  $updatedAgentInfo = Get-CimInstance Win32_Process -Filter "ProcessId = $($updatedAgent.Id)"
  $updatedAgentPath = $updatedAgentInfo.ExecutablePath
  $updatedAgentCommandLine = $updatedAgentInfo.CommandLine
} else {
  $updatedAgentInfo = Get-CimInstance Win32_Process -Filter "ProcessId = $($updatedAgent.Id)"
  $updatedAgentCommandLine = $updatedAgentInfo.CommandLine
}
$updaterResult.processId = $updatedAgent.Id
$updaterResult.processPath = $updatedAgentPath
$updaterResult.processCommandLine = $updatedAgentCommandLine
if ($updatedAgentPath -ine $agentPath) {
  $updaterResult.processStartResult = "failed: process path mismatch"
  throw "updater started '$updatedAgentPath' instead of '$agentPath'"
}
if ($updatedAgentCommandLine -notmatch '--autostart' -or $updatedAgentCommandLine -notmatch '--service') {
  $updaterResult.processStartResult = "failed: service startup arguments missing"
  throw "updater started the agent without the expected --autostart --service arguments: $updatedAgentCommandLine"
}
$updaterResult.processStartResult = "passed"
$updaterResult.result = "passed"
Write-Host "PASS updater lifecycle (shutdown=$($updaterResult.shutdownWaitExitCode); installer=$($updaterResult.installerExitCode); exe=$($updaterResult.executablePath); cleanup=$($updaterResult.cleanupResult); start=$($updaterResult.processStartResult); pid=$($updaterResult.processId); path=$($updaterResult.processPath); cmd=$($updaterResult.commandExitCode))"

Write-Host "NOT TESTED: interactive tray visibility requires an interactive Windows desktop"
if ($validationFailures.Count -gt 0) { throw ($validationFailures -join [Environment]::NewLine) }
} catch {
  if ($updaterResult -and $updaterResult.result -ne "passed" -and -not $updaterResult.error) {
    $updaterResult.error = $_.Exception.Message
  }
  $validationFailures.Add($_.Exception.Message)
  throw
} finally {
  Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  if ($updateDir -and (Test-Path $updateDir)) {
    try {
      Remove-Item -LiteralPath $updateDir -Recurse -Force -ErrorAction Stop
      $updaterResult.harnessTempCleanupResult = if (Test-Path $updateDir) { "failed" } else { "removed-after-test" }
    } catch {
      $updaterResult.harnessTempCleanupResult = "failed: $($_.Exception.Message)"
      $validationFailures.Add($updaterResult.harnessTempCleanupResult)
    }
  } elseif ($updaterResult) {
    $updaterResult.harnessTempCleanupResult = "already-removed"
  }
  if ($updateMarker) { Remove-Item -LiteralPath $updateMarker -Force -ErrorAction SilentlyContinue }
  @{
    commit = $env:GITHUB_SHA
    status = if ($validationFailures.Count -eq 0) { "passed" } else { "failed" }
    failures = @($validationFailures)
    scenarios = $scenarioResults
    interactiveTrayVisibility = "not tested; GitHub-hosted runner does not provide a validated interactive desktop"
  } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $ResultsDirectory "windows-validation.json")
  Stop-Transcript | Out-Null
}
