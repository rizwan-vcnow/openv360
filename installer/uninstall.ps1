# openv360 agent uninstaller for Windows.
#   & ([scriptblock]::Create((irm https://YOUR-SERVER/uninstall.ps1)))
# This is a user-visible uninstall: it removes the named startup task, stops the
# agent, runs the signed application uninstaller, and removes local agent data.
$ErrorActionPreference = "Stop"
function Say($m) { Write-Host "==> $m" -ForegroundColor Cyan }

Say "Preparing Openv360 for removal"
$dataDir = Join-Path $env:APPDATA "org.openv360.agent"
$updateMarker = Join-Path $dataDir "update-in-progress"
if (Test-Path $dataDir) {
  New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dataDir "standdown"), [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString())
  # Prevent the two-minute recovery task from restarting the agent while it is
  # being removed. The task is explicitly named "openv360" in Task Scheduler.
  Remove-Item -LiteralPath $updateMarker -Force -ErrorAction SilentlyContinue
}

Say "Removing the Openv360 startup and recovery task"
$task = Get-ScheduledTask -TaskName "openv360" -ErrorAction SilentlyContinue
if ($task) {
  Stop-ScheduledTask -TaskName "openv360" -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName "openv360" -Confirm:$false
}

Say "Stopping Openv360 processes"
Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue | Stop-Process -Force
$deadline = (Get-Date).AddSeconds(15)
while ((Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
  Start-Sleep -Milliseconds 250
}
if (Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) {
  throw "Openv360 is still running. The startup task has been removed; close the remaining process and run the uninstaller again."
}

$installDir = Join-Path $env:LOCALAPPDATA "openv360"
$uninst = Join-Path $installDir "uninstall.exe"
if (Test-Path $uninst) {
  $p = Start-Process -FilePath $uninst -ArgumentList "/S" -Wait -PassThru
  if ($p.ExitCode -ne 0) { throw "Openv360 application uninstaller exited with code $($p.ExitCode)" }
} elseif (Test-Path $installDir) {
  Remove-Item -LiteralPath $installDir -Recurse -Force
}

if (Test-Path $dataDir) { Remove-Item -LiteralPath $dataDir -Recurse -Force }
# Remove any legacy per-user Run entry created by older builds.
Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -Name "org.openv360.agent" -ErrorAction SilentlyContinue
if (Get-ScheduledTask -TaskName "openv360" -ErrorAction SilentlyContinue) {
  throw "Openv360 startup task still exists; manual cleanup is required."
}
Say "Openv360 has been uninstalled. Its startup task and local agent data have been removed."
