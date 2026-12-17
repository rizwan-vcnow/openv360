//! Agent self-update.
//!
//! A low-frequency background check asks the server for the latest release for
//! this machine's OS/arch. When a strictly newer version is available and
//! updating is allowed, it applies the update by re-running the SAME installer
//! flow that first set the agent up (so we reuse already-tested, signed install
//! paths rather than hand-rolling binary surgery), then shuts the agent down so
//! the service manager relaunches the new build.
//!
//! The checker is defensive: it never panics, logs at info/warn, and treats any
//! error as "try again next cycle".

use crate::Agent;
use std::process::Command;

#[cfg(any(target_os = "macos", windows, test))]
fn select_checksum(provided: Option<&str>, sidecar: Option<&str>, required: bool) -> anyhow::Result<Option<String>> {
    let value = provided.or(sidecar).map(str::trim);
    let Some(value) = value else {
        anyhow::ensure!(!required, "required SHA-256 checksum is missing");
        return Ok(None);
    };
    anyhow::ensure!(
        value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit()),
        "SHA-256 checksum is malformed"
    );
    Ok(Some(value.to_ascii_lowercase()))
}

#[cfg(any(target_os = "macos", windows, test))]
fn verify_sha256(bytes: &[u8], expected: &str) -> anyhow::Result<()> {
    use sha2::{Digest, Sha256};
    let actual = hex::encode(Sha256::digest(bytes));
    anyhow::ensure!(actual.eq_ignore_ascii_case(expected), "SHA-256 checksum mismatch");
    Ok(())
}

/// The launchd/installer bundle identifier (matches the installers).
#[cfg(target_os = "macos")]
const APP_ID: &str = "org.openv360.agent";

/// CPU architecture string understood by `GET /api/agent/release`.
fn current_arch() -> &'static str {
    if cfg!(target_arch = "x86_64") {
        "x86_64"
    } else if cfg!(target_arch = "aarch64") {
        "aarch64"
    } else {
        // Anything else won't match a published artifact; the server no-ops.
        std::env::consts::ARCH
    }
}

/// Parse a semver string, tolerating a leading `v` and trailing build metadata.
fn parse_version(s: &str) -> Option<semver::Version> {
    semver::Version::parse(s.trim().trim_start_matches('v')).ok()
}

/// Run one update check. Returns `true` if an update was launched and the caller
/// should begin a clean shutdown so the new version takes over.
pub async fn check_once(agent: &Agent) -> bool {
    match try_check(agent).await {
        Ok(launched) => launched,
        Err(e) => {
            log::warn!("update check failed (will retry): {e:#}");
            false
        }
    }
}

async fn try_check(agent: &Agent) -> anyhow::Result<bool> {
    let (server_url, local_enabled, server_switch) = {
        let c = agent.config.lock().unwrap();
        (c.server_url.clone(), c.auto_update, c.settings.agent_auto_update)
    };
    let Some(server_url) = server_url else {
        return Ok(false);
    };
    let Some(client) = agent.client() else {
        return Ok(false);
    };

    let os = crate::platform::os_name();
    let arch = current_arch();
    let rel = client.release(os, arch).await.map_err(|e| anyhow::anyhow!("{e}"))?;

    let current = parse_version(env!("CARGO_PKG_VERSION"))
        .ok_or_else(|| anyhow::anyhow!("bad local version"))?;
    let Some(latest) = parse_version(&rel.version) else {
        log::warn!("server reported unparseable version {:?}", rel.version);
        return Ok(false);
    };
    let min = parse_version(&rel.min_supported).unwrap_or_else(|| semver::Version::new(0, 0, 0));

    let newer = latest > current;
    // Surface "update available" in the UI regardless of whether we apply it.
    agent.status.lock().unwrap().update_available = newer.then(|| latest.to_string());

    if !newer {
        log::info!("up to date (v{current}, latest v{latest})");
        return Ok(false);
    }

    // The administrator can hard-disable updates from the server; that wins.
    if server_switch == Some(false) {
        log::info!("update to v{latest} available but disabled by administrator");
        return Ok(false);
    }
    // Otherwise the local flag governs, except a below-minimum build updates even
    // if the user turned the local flag off (an unsupported agent must move on).
    let forced = current < min;
    if !local_enabled && !forced {
        log::info!("update to v{latest} available but auto-update is off");
        return Ok(false);
    }

    let Some(url) = rel.url.clone() else {
        log::info!("update to v{latest} available but the server has no download URL");
        return Ok(false);
    };

    log::warn!(
        "updating from v{current} to v{latest}{}{}",
        if forced { " (current build is below the minimum supported version)" } else { "" },
        if rel.notes.trim().is_empty() { String::new() } else { format!(" — {}", rel.notes.trim()) },
    );

    apply(&client, &server_url, &rel, &url).await?;
    Ok(true)
}

/// Download `url` and verify its sha256 against `expected` when one is given.
#[cfg(any(target_os = "macos", windows))]
async fn download_verified(
    client: &crate::api::Client,
    url: &str,
    expected: Option<&str>,
    dest: &std::path::Path,
) -> anyhow::Result<()> {
    let bytes = client.download(url).await?;
    #[cfg(windows)]
    let sidecar = if expected.is_none() {
        Some(String::from_utf8(client.download(&format!("{url}.sha256")).await?)?)
    } else {
        None
    };
    #[cfg(not(windows))]
    let sidecar: Option<String> = None;
    let want = select_checksum(expected, sidecar.as_deref(), cfg!(windows))?;
    if let Some(want) = want {
        verify_sha256(&bytes, &want).map_err(|_| anyhow::anyhow!("sha256 mismatch for {url}"))?;
        log::info!("verified sha256 of downloaded artifact");
    }
    std::fs::write(dest, &bytes)?;
    Ok(())
}

#[cfg(test)]
mod checksum_tests {
    use super::{select_checksum, verify_sha256};
    use sha2::{Digest, Sha256};

    #[test]
    fn checksum_selection_requires_valid_metadata_when_required() {
        let hash = "a".repeat(64);
        assert_eq!(select_checksum(None, Some(&hash), true).unwrap(), Some(hash.clone()));
        assert_eq!(select_checksum(Some(&hash), None, true).unwrap(), Some(hash));
        assert!(select_checksum(None, None, true).is_err());
        assert!(select_checksum(None, Some("bad"), true).is_err());
    }

    #[test]
    fn checksum_comparison_rejects_modified_artifacts() {
        let bytes = b"test installer bytes";
        let hash = hex::encode(Sha256::digest(bytes));
        assert!(verify_sha256(bytes, &hash).is_ok());
        assert!(verify_sha256(b"modified installer bytes", &hash).is_err());
    }
}

/// A unique, empty temp directory for this update attempt.
fn temp_dir() -> anyhow::Result<std::path::PathBuf> {
    let dir = std::env::temp_dir().join(format!("openv360-update-{}", uuid::Uuid::new_v4()));
    // Fail if this unpredictable path already exists rather than reusing it.
    std::fs::create_dir(&dir)?;
    Ok(dir)
}

#[cfg(any(windows, test))]
fn windows_update_command(dir: &std::path::Path) -> String {
    // Wait for the agent's clean shutdown, then run NSIS synchronously. The
    // installer is removed only after NSIS exits. Silent NSIS installs do not
    // guarantee the finish-page app launch, so start the installed current-user
    // executable explicitly after cleanup. Use the generated directory name
    // relative to its parent rather than interpolating an arbitrary TEMP path.
    let dir_name = dir.file_name().expect("update temp directory has a name").to_string_lossy();
    let log = r#""%TEMP%\openv360-update.log""#;
    let marker = r#""%APPDATA%\org.openv360.agent\update-in-progress""#;
    let exe = r#""%LOCALAPPDATA%\openv360\openv360-agent.exe""#;
    [
        format!(r#"echo updater_started>{log}"#),
        r#"powershell.exe -NoProfile -NonInteractive -Command "$deadline = (Get-Date).AddSeconds(30); while ((Get-Process -Name 'openv360-agent' -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }; if (Get-Process -Name 'openv360-agent' -ErrorAction SilentlyContinue) { exit 4 }""#.to_string(),
        r#"set "SHUTDOWN_WAIT_EXIT=!ERRORLEVEL!""#.to_string(),
        format!(r#"echo shutdown_wait_exit=!SHUTDOWN_WAIT_EXIT!>>{log}"#),
        format!(r#"if not "!SHUTDOWN_WAIT_EXIT!"=="0" (rmdir /s /q "{dir_name}" & del /q {marker} >nul 2>&1 & exit /b !SHUTDOWN_WAIT_EXIT!)"#),
        format!(r#""{dir_name}\openv360-setup.exe" /S"#),
        r#"set "INSTALLER_EXIT=!ERRORLEVEL!""#.to_string(),
        format!(r#"echo installer_exit=!INSTALLER_EXIT!>>{log}"#),
        format!(r#"echo executable="%LOCALAPPDATA%\openv360\openv360-agent.exe">>{log}"#),
        format!(r#"rmdir /s /q "{dir_name}""#),
        format!(r#"if exist "{dir_name}" (echo cleanup=failed>>{log} & del /q {marker} >nul 2>&1 & exit /b 2)"#),
        format!(r#"echo cleanup=passed>>{log}"#),
        format!(r#"if not "!INSTALLER_EXIT!"=="0" (del /q {marker} >nul 2>&1 & exit /b !INSTALLER_EXIT!)"#),
        format!(r#"if not exist {exe} (echo process_start=missing-executable>>{log} & del /q {marker} >nul 2>&1 & exit /b 3)"#),
        format!(r#"start "" {exe} --autostart --service"#),
        r#"set "START_EXIT=!ERRORLEVEL!""#.to_string(),
        format!(r#"echo process_start_command_exit=!START_EXIT!>>{log}"#),
        format!(r#"if not "!START_EXIT!"=="0" (echo process_start=failed>>{log} & del /q {marker} >nul 2>&1 & exit /b !START_EXIT!)"#),
        r#"powershell.exe -NoProfile -NonInteractive -Command "$deadline = (Get-Date).AddSeconds(30); do { $p = Get-Process -Name 'openv360-agent' -ErrorAction SilentlyContinue | Select-Object -First 1; if ($p) { break }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline); if (-not $p) { exit 5 }; Add-Content -LiteralPath (Join-Path $env:TEMP 'openv360-update.log') -Value ('process_start=passed pid=' + $p.Id + ' path=' + $p.Path)""#.to_string(),
        r#"set "START_WAIT_EXIT=!ERRORLEVEL!""#.to_string(),
        format!(r#"if not "!START_WAIT_EXIT!"=="0" (echo process_start=failed>>{log} & del /q {marker} >nul 2>&1 & exit /b !START_WAIT_EXIT!)"#),
        format!(r#"del /q {marker} >nul 2>&1"#),
        format!(r#"if exist {marker} (echo update_marker_cleanup=failed>>{log} & exit /b 6)"#),
        format!(r#"echo update_marker_cleanup=passed>>{log}"#),
        r#"exit /b 0"#.to_string(),
    ]
    .join(" & ")
}

#[cfg(windows)]
fn windows_update_marker() -> anyhow::Result<std::path::PathBuf> {
    let app_data = std::env::var_os("APPDATA")
        .ok_or_else(|| anyhow::anyhow!("APPDATA is unavailable for the per-user update marker"))?;
    let config_dir = std::path::PathBuf::from(app_data).join("org.openv360.agent");
    std::fs::create_dir_all(&config_dir)?;
    let marker = config_dir.join("update-in-progress");
    std::fs::write(&marker, b"Openv360 update in progress\n")?;
    Ok(marker)
}

#[cfg(unix)]
fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

// ---------- Linux ----------
// Re-run the published installer with `--server` (no code: already enrolled).
// install.sh updates the .deb/AppImage in place and restarts the systemd user
// service, so we don't need to touch binaries ourselves.
#[cfg(target_os = "linux")]
async fn apply(
    client: &crate::api::Client,
    server_url: &str,
    _rel: &crate::api::ReleaseInfo,
    _url: &str,
) -> anyhow::Result<()> {
    // We fetch install.sh and run it as root-ish via the service; over plaintext
    // http an on-path attacker could swap in a malicious script (RCE). macOS and
    // Windows verify a sha256 of their artifact; the Linux script path has no such
    // check, so require https here. http deployments simply skip auto-update (the
    // admin can update manually) rather than accept a code-injection vector.
    if !server_url.starts_with("https://") {
        anyhow::bail!(
            "auto-update over an unencrypted (http) server is disabled for safety — \
             a man-in-the-middle could inject a malicious installer. Use https, or update manually."
        );
    }
    let dir = temp_dir()?;
    let script = dir.join("install.sh");
    let bytes = client.download(&format!("{server_url}/install.sh")).await?;
    std::fs::write(&script, bytes)?;
    // Give ourselves a moment to exit cleanly before the installer restarts the
    // service; run detached so it outlives this process.
    let cmd = format!(
        "sleep 2; sh {} --server {} >/dev/null 2>&1",
        shell_quote(&script.to_string_lossy()),
        shell_quote(server_url),
    );
    Command::new("sh").arg("-c").arg(cmd).spawn()?;
    log::info!("launched installer to update in place");
    Ok(())
}

// ---------- macOS ----------
// Replace the .app bundle from the downloaded tarball, then kickstart the
// launchd service so the new binary runs.
#[cfg(target_os = "macos")]
async fn apply(
    client: &crate::api::Client,
    _server_url: &str,
    rel: &crate::api::ReleaseInfo,
    url: &str,
) -> anyhow::Result<()> {
    let dir = temp_dir()?;
    let tgz = dir.join("openv360.app.tar.gz");
    download_verified(client, url, rel.sha256.as_deref(), &tgz).await?;

    let exe = std::env::current_exe()?;
    let app_root = exe
        .ancestors()
        .find(|p| p.extension().is_some_and(|e| e == "app"))
        .map(|p| p.to_path_buf())
        .ok_or_else(|| anyhow::anyhow!("could not locate the .app bundle from {exe:?}"))?;
    let parent = app_root
        .parent()
        .ok_or_else(|| anyhow::anyhow!("app bundle has no parent dir"))?;
    let uid = unsafe { getuid() };

    let cmd = format!(
        "sleep 2; osascript -e 'quit app \"openv360\"' >/dev/null 2>&1 || true; \
         rm -rf {app}; tar -xzf {tgz} -C {parent}; \
         xattr -dr com.apple.quarantine {app} >/dev/null 2>&1 || true; \
         launchctl kickstart -k gui/{uid}/{id} >/dev/null 2>&1 || open {app}",
        app = shell_quote(&app_root.to_string_lossy()),
        tgz = shell_quote(&tgz.to_string_lossy()),
        parent = shell_quote(&parent.to_string_lossy()),
        uid = uid,
        id = APP_ID,
    );
    Command::new("sh").arg("-c").arg(cmd).spawn()?;
    log::info!("launched macOS updater (will replace bundle and kickstart service)");
    Ok(())
}

// ---------- Windows ----------
// Run the NSIS setup silently, then launch the installed current-user agent.
#[cfg(windows)]
async fn apply(
    client: &crate::api::Client,
    _server_url: &str,
    rel: &crate::api::ReleaseInfo,
    url: &str,
) -> anyhow::Result<()> {
    let dir = temp_dir()?;
    let setup = dir.join("openv360-setup.exe");
    if let Err(err) = download_verified(client, url, rel.sha256.as_deref(), &setup).await {
        let _ = std::fs::remove_dir_all(&dir);
        return Err(err);
    }
    // The detached updater waits for this process to exit before replacing its
    // executable, then re-launches it with the service watchdog enabled.
    let cmd = windows_update_command(&dir);
    let Some(temp_parent) = dir.parent() else {
        let _ = std::fs::remove_dir_all(&dir);
        anyhow::bail!("update temp directory has no parent");
    };
    let marker = match windows_update_marker() {
        Ok(marker) => marker,
        Err(err) => {
            let _ = std::fs::remove_dir_all(&dir);
            return Err(err);
        }
    };
    if let Err(err) = Command::new("cmd").current_dir(temp_parent).args(["/V:ON", "/C", &cmd]).spawn() {
        let _ = std::fs::remove_file(marker);
        let _ = std::fs::remove_dir_all(&dir);
        return Err(err.into());
    }
    log::info!("launched Windows updater; it will wait for agent exit, install, clean up, and start the current-user agent");
    Ok(())
}

#[cfg(target_os = "macos")]
unsafe fn getuid() -> u32 {
    unsafe extern "C" {
        fn getuid() -> u32;
    }
    unsafe { getuid() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arch_is_known() {
        assert!(matches!(current_arch(), "x86_64" | "aarch64"));
    }

    #[test]
    fn version_parsing_is_lenient() {
        assert_eq!(parse_version("v1.2.3").unwrap(), semver::Version::new(1, 2, 3));
        assert_eq!(parse_version(" 0.1.0 ").unwrap(), semver::Version::new(0, 1, 0));
        assert!(parse_version("not-a-version").is_none());
    }

    #[test]
    fn newer_versions_compare_greater() {
        let a = parse_version("0.1.0").unwrap();
        let b = parse_version("0.2.0").unwrap();
        assert!(b > a);
        assert!(parse_version("0.1.0").unwrap() <= parse_version("0.1.0").unwrap());
    }

    #[test]
    fn windows_update_command_waits_installs_cleans_and_starts_current_user_agent() {
        let dir = std::path::Path::new("openv360-update-test");
        let command = windows_update_command(dir);
        let wait = command.find("Get-Process -Name 'openv360-agent'").unwrap();
        let installer = command.find(r#""openv360-update-test\openv360-setup.exe" /S"#).unwrap();
        let installer_cleanup_offset = command[installer..].find(r#"rmdir /s /q "openv360-update-test""#).unwrap();
        let cleanup = installer + installer_cleanup_offset;
        let installed_exe = command.find(r#"if not exist "%LOCALAPPDATA%\openv360\openv360-agent.exe""#).unwrap();
        let launch = command.find(r#"start "" "%LOCALAPPDATA%\openv360\openv360-agent.exe""#).unwrap();
        assert!(wait < installer);
        assert!(installer < cleanup);
        assert!(cleanup < installed_exe);
        assert!(installed_exe < launch);
        assert!(command.contains("--autostart --service"));
        assert!(command.contains("set \"INSTALLER_EXIT=!ERRORLEVEL!\""));
        assert!(command.contains("cleanup=passed"));
        assert!(command.contains("process_start_command_exit=!START_EXIT!"));
        assert!(command.contains(r#""%APPDATA%\org.openv360.agent\update-in-progress""#));
        assert!(command.contains("update_marker_cleanup=passed"));
        assert!(command.contains("process_start=passed pid="));
    }
}
