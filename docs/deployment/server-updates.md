# Pinned server updates

Openv360 server updates must use a reviewed version tag or full 40-character
commit SHA. Do not update from the moving `main` branch. A local source checkout
used by `deploy/setup-server.sh` must be clean and pushed to the configured
remote; setup fetches that exact commit into the install directory so later
updates can check out explicit pins. For a remote bootstrap,
provide `OPENV360_REF` as a reviewed tag or full commit SHA. The existing v0.1.6
baseline is not changed by this workflow; after repository corrections are
committed, use that reviewed commit SHA for the production installation.

Before updating:

1. Create an encrypted backup with `openv360 backup`.
2. Copy the backup off-host and confirm it is readable with the recovery key.
3. Record the currently deployed commit SHA and confirm the target tag/commit.
4. Check migration notes and schedule a maintenance window.

Then request the exact target:

```sh
openv360 update <reviewed-version-tag>
# or, for an untagged reviewed correction:
openv360 update <full-40-character-commit-sha>
```

The command refuses a missing pin, an invalid pin, a dirty checkout, or a
checkout without Git metadata. It checks out the resolved commit, rebuilds, waits
for an HTTP health check that also queries PostgreSQL, and returns the code to the previous commit if
startup or health validation fails. This
code rollback does **not** reverse database migrations. Restore the full
pre-update backup if the new schema is not compatible with the previous code.
Verify health and application behavior before discarding the backup.
The command requires an interactive `YES` confirmation that the off-host backup
is ready. Non-interactive callers must set
`OPENV360_OFFHOST_BACKUP_CONFIRMED=yes` only after verifying that backup.

## Windows agent integrity

The release workflow publishes a SHA-256 sidecar for the stable-named Windows
installer. The PowerShell installer and the Windows self-updater require that
sidecar and stop before installation if it is absent, malformed, or does not
match the downloaded executable. SHA-256 verification confirms that the
installer matches the checksum fetched over HTTPS. It does **not** establish
publisher identity and is not Authenticode signing. The release process does
not currently sign Windows binaries; organizations requiring publisher identity
should distribute only binaries signed by a trusted code-signing certificate.
