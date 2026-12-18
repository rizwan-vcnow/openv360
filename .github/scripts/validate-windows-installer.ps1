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

# The isolated runner cannot trigger an interactive per-user logon task. Do not
# launch the app manually and misreport that as automatic startup. The child
# installer test above verifies task registration and the exact service-mode
# launch request; the real NSIS package test below verifies installed files.
$validEventsPath = Join-Path $ResultsDirectory "valid-events.txt"
$validEvents = @(Get-Content -LiteralPath $validEventsPath)
if ($validEvents -notcontains "scheduled-task-registered") {
  throw "installer did not register the visible per-user startup/recovery task"
}
if ($validEvents -notcontains "agent-start-args:--autostart,--service") {
  throw "installer did not request agent launch with --autostart --service"
}
$scenarioResults.Add([pscustomobject]@{
  scenario = "installed-agent-startup-configuration"
  scheduledTaskRegistered = $true
  serviceModeLaunchRequested = $true
  interactiveLogonExecution = "requires interactive Windows pilot"
  result = "passed"
})
Write-Host "PASS startup configuration (visible task registered; service-mode launch requested; interactive logon execution reserved for pilot)"

# Validate the updater implementation from its Rust source and its Windows unit
# test. The Rust test executes against the exact windows_update_command() builder;
# this avoids a second, independently hard-coded cmd.exe implementation in CI.
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$updateSourcePath = Join-Path $repoRoot "agent/src-tauri/src/update.rs"
$updateSource = Get-Content -LiteralPath $updateSourcePath -Raw
$requiredUpdaterPatterns = @(
  'fn windows_update_command',
  'Get-Process -Name ''openv360-agent''',
  'SHUTDOWN_WAIT_EXIT',
  'INSTALLER_EXIT',
  'rmdir /s /q',
  '--autostart --service',
  'update_marker_cleanup=passed',
  'process_start=passed pid='
)
foreach ($pattern in $requiredUpdaterPatterns) {
  if ($updateSource -notmatch [regex]::Escape($pattern)) {
    throw "Rust Windows updater is missing required lifecycle operation: $pattern"
  }
}
$scenarioResults.Add([pscustomobject]@{
  scenario = "windows-updater-command-contract"
  implementation = "agent/src-tauri/src/update.rs"
  runtimeUnitTest = "cargo test validates the exact command builder"
  result = "passed"
})
Write-Host "PASS updater command contract (exact Rust command builder is covered by cargo tests)"

# Check the real uninstall entry points remain transparent and remove recovery
# before local files. Runtime process teardown is validated on an interactive
# pilot because GitHub-hosted runners cannot reproduce a user's logon session.
$uninstallScriptPath = Join-Path $repoRoot "installer/uninstall.ps1"
$uninstallScript = Get-Content -LiteralPath $uninstallScriptPath -Raw
foreach ($pattern in @('Get-ScheduledTask', 'Stop-ScheduledTask', 'Unregister-ScheduledTask', 'TaskName "openv360"', 'Stop-Process', 'uninstall.exe')) {
  if ($uninstallScript -notmatch [regex]::Escape($pattern)) {
    throw "Windows uninstaller is missing required transparent cleanup operation: $pattern"
  }
}
$scenarioResults.Add([pscustomobject]@{
  scenario = "windows-uninstall-contract"
  removesNamedStartupTask = $true
  stopsAgentBeforeRemoval = $true
  interactiveRuntimeRemoval = "requires interactive Windows pilot"
  result = "passed"
})
Write-Host "PASS uninstall contract (named task removal and agent shutdown are present)"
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
# Child checksum scenarios intentionally exit 1 when rejecting invalid artifacts.
# Return an explicit success code from the parent only after all assertions and
# transcript/artifact finalization have completed without throwing.
if ($validationFailures.Count -eq 0) { exit 0 }
exit 1
