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

  function Get-Process {
    [CmdletBinding()]
    param([string]$Name)
    Add-ValidationEvent "existing-agent-checked"
    [pscustomobject]@{ ProcessName = $Name; Id = 12345 }
  }

  function Stop-Process {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [switch]$Force)
    process { Add-ValidationEvent "existing-agent-stopped" }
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

  function Register-ScheduledTask {
    [CmdletBinding()]
    param([string]$TaskName, $Action, [object[]]$Trigger, $Settings, [switch]$Force)
    Add-ValidationEvent "scheduled-task-registered"
  }

  $script:ValidationInstallerHash = $null
  $global:LASTEXITCODE = 0
  & $InstallerScript -Server "https://validation.invalid" -ReleaseBase "https://validation.invalid/downloads"
  $installerExitCode = $global:LASTEXITCODE
  exit $installerExitCode
}

New-Item -ItemType Directory -Force $ResultsDirectory | Out-Null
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
      $agentAt = [Array]::IndexOf([string[]]$events, "agent-started")
      if (-not ($verifyAt -ge 0 -and $verifyAt -lt $stopAt -and $stopAt -lt $installerAt -and $installerAt -lt $agentAt)) {
        throw "valid scenario did not verify checksum before stopping/replacing the existing agent: $($events -join ', ')"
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

# Run the updater's Windows cmd command shape synchronously with the actual built
# installer. cmd waits for NSIS to exit before executing rmdir.
Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
$updateDirName = "openv360-update-$([guid]::NewGuid())"
$updateDir = Join-Path $env:TEMP $updateDirName
New-Item -ItemType Directory -Path $updateDir | Out-Null
Copy-Item $builtInstallerPath (Join-Path $updateDir "openv360-setup.exe")
$command = "timeout /t 5 >nul & `"$updateDirName\openv360-setup.exe`" /S & rmdir /s /q `"$updateDirName`""
Push-Location $env:TEMP
try {
  & $env:ComSpec /C $command
  $updateExit = $LASTEXITCODE
} finally {
  Pop-Location
}
if ($updateExit -ne 0) { throw "updater command returned $updateExit" }
if (Test-Path $updateDir) { throw "updater temp directory remains after installer completion: $updateDirName" }
if (-not (Test-Path $agentPath)) { throw "updater installer did not leave the agent installed" }
$updatedAgent = $null
for ($i = 0; $i -lt 30; $i++) {
  $updatedAgent = Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue
  if ($updatedAgent) { break }
  Start-Sleep -Seconds 1
}
if (-not $updatedAgent) { throw "updater-installed agent did not start after NSIS completed" }
$scenarioResults.Add([pscustomobject]@{ scenario = "updater-install-and-temp-cleanup"; commandExitCode = $updateExit; tempDirectoryRemoved = $true; result = "passed" })
Write-Host "PASS updater command completed installer and removed its temporary directory"

Write-Host "NOT TESTED: interactive tray visibility requires an interactive Windows desktop"
if ($validationFailures.Count -gt 0) { throw ($validationFailures -join [Environment]::NewLine) }
} catch {
  $validationFailures.Add($_.Exception.Message)
  throw
} finally {
  Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  @{
    commit = $env:GITHUB_SHA
    status = if ($validationFailures.Count -eq 0) { "passed" } else { "failed" }
    failures = @($validationFailures)
    scenarios = $scenarioResults
    interactiveTrayVisibility = "not tested; GitHub-hosted runner does not provide a validated interactive desktop"
  } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $ResultsDirectory "windows-validation.json")
  Stop-Transcript | Out-Null
}
