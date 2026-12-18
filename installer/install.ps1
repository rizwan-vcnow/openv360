# openv360 agent installer for Windows (no administrator rights needed).
#
#   & ([scriptblock]::Create((irm https://YOUR-SERVER/install.ps1))) -Code ABCD-EFGH
#
param(
  [string]$Code = "",
  [string]$Server = "__OPENV360_SERVER_URL__",
  [string]$ReleaseBase = "__OPENV360_RELEASE_BASE__"
)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"   # makes Invoke-WebRequest much faster
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Say($m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Warn($m) { Write-Host "warning: $m" -ForegroundColor Yellow }
function Die($m) { Write-Host "error: $m" -ForegroundColor Red; exit 1 }

if ($Server -like "__OPENV360*" -or -not $Server) { Die "no server address. Use -Server https://your-server -Code ABCD-EFGH" }
$Server = $Server.TrimEnd("/")
if ($ReleaseBase -like "__OPENV360*" -or -not $ReleaseBase) { $ReleaseBase = "$Server/downloads" }
if ($Server -notmatch '^https://[A-Za-z0-9.:_/-]+$') { Die "server address must use HTTPS" }
if ($ReleaseBase -notmatch '^https://[A-Za-z0-9.:_/-]+$') { Die "release base must use HTTPS" }
if ($Code) {
  $Code = $Code.ToUpper()
  if ($Code -notmatch '^[A-Z0-9]{4}-?[A-Z0-9]{4}$') { Die "enrollment code should look like ABCD-EFGH" }
}
if (-not [Environment]::Is64BitOperatingSystem) { Die "openv360 needs 64-bit Windows" }

$tmp = Join-Path $env:TEMP "openv360-setup-$([guid]::NewGuid()).exe"
$checksumFile = "$tmp.sha256"
$artifactUrl = "$ReleaseBase/openv360-agent_x64-setup.exe"
Say "Downloading openv360"
try {
  Invoke-WebRequest -UseBasicParsing -Uri $artifactUrl -OutFile $tmp
  Invoke-WebRequest -UseBasicParsing -Uri "$artifactUrl.sha256" -OutFile $checksumFile
  $expected = (Get-Content -Raw -Path $checksumFile).Trim()
  if ($expected -notmatch '^[A-Fa-f0-9]{64}$') { throw "checksum sidecar is missing or malformed" }
  $actual = (Get-FileHash -Algorithm SHA256 -Path $tmp).Hash
  if ($actual -ine $expected) { throw "downloaded installer does not match its SHA-256 checksum" }
} catch {
  Remove-Item $tmp, $checksumFile -Force -ErrorAction SilentlyContinue
  Die "download or checksum verification failed: $($_.Exception.Message)"
}
Remove-Item $checksumFile -Force -ErrorAction SilentlyContinue

# Put the running build into an explicit controlled-stop state before replacing
# it, so its watchdog cannot race the installer and relaunch the old executable.
$dataDir = Join-Path $env:APPDATA "org.openv360.agent"
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
[IO.File]::WriteAllText((Join-Path $dataDir "standdown"), [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString())
Get-Process openv360-agent -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
$stopDeadline = (Get-Date).AddSeconds(15)
while ((Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) -and (Get-Date) -lt $stopDeadline) {
  Start-Sleep -Milliseconds 250
}
if (Get-Process -Name "openv360-agent" -ErrorAction SilentlyContinue) {
  Remove-Item (Join-Path $dataDir "standdown") -Force -ErrorAction SilentlyContinue
  Die "existing Openv360 process did not stop; installer has not replaced it"
}
Say "Installing"
try {
  $p = Start-Process -FilePath $tmp -ArgumentList "/S" -Wait -PassThru
  if ($p.ExitCode -ne 0) { throw "installer exited with code $($p.ExitCode)" }
} catch {
  Remove-Item (Join-Path $dataDir "standdown") -Force -ErrorAction SilentlyContinue
  Die "installation failed: $($_.Exception.Message)"
} finally {
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}

if ($Code) {
  $dir = Join-Path $env:APPDATA "org.openv360.agent"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $json = '{"serverUrl":"' + $Server + '","code":"' + $Code + '"}'
  [IO.File]::WriteAllText((Join-Path $dir "enroll.json"), $json, (New-Object Text.UTF8Encoding($false)))
}

$exe = Join-Path $env:LOCALAPPDATA "openv360\openv360-agent.exe"
if (-not (Test-Path $exe)) { Die "installed app not found at $exe" }

# Windows does not run this desktop agent as a privileged Windows service.
# A visible, per-user Scheduled Task starts it at sign-in and checks every two
# minutes for an unexpected exit. The agent's own watchdog handles fast recovery.
# The task is deliberately named and documented so the employee/admin can inspect
# or remove it; this is not a hidden persistence mechanism.
$guard = Join-Path $env:LOCALAPPDATA "openv360\openv360-guard.ps1"
$exeBase64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($exe))
@"
`$exe = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$exeBase64'))
`$updateMarker = Join-Path `$env:APPDATA 'org.openv360.agent\update-in-progress'
if ((Test-Path `$exe) -and -not (Test-Path `$updateMarker) -and -not (Get-Process -Name 'openv360-agent' -ErrorAction SilentlyContinue)) {
  Start-Process -FilePath `$exe -ArgumentList '--autostart','--service'
}
"@ | Set-Content -Path $guard -Encoding UTF8

$action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$guard`""
$atLogon   = New-ScheduledTaskTrigger -AtLogOn
# A finite but long repetition duration is accepted by Task Scheduler and is
# re-armed at every interactive sign-in.
$repeat    = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 2) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName "openv360" -Description "Openv360 visible employee activity agent startup and recovery. Remove with the Openv360 uninstaller." -Action $action -Trigger @($atLogon, $repeat) -Settings $settings -Force -ErrorAction Stop | Out-Null
if (-not (Get-ScheduledTask -TaskName "openv360" -ErrorAction SilentlyContinue)) {
  Die "startup task registration could not be verified; the agent is installed but automatic startup is not configured"
}
Say "Installed visible startup/recovery task (sign-in + 2-minute recovery check)"

Remove-Item (Join-Path $dataDir "standdown") -Force -ErrorAction SilentlyContinue
Say "Starting openv360 in service mode"
Start-Process -FilePath $exe -ArgumentList @('--autostart','--service')
if ($Code) { Say "Done. openv360 is connecting to $Server - look for its icon in the system tray." }
else { Say "Done. Open openv360 and enter your server address ($Server) and enrollment code." }
