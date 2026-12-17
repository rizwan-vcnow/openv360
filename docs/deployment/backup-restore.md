# Encrypted backups and restore

The `openv360 backup` command creates one encrypted archive containing:

- A custom-format PostgreSQL dump from database `worklens` as role `worklens`.
- The full `/data` directory, including screenshots, other application files, and `/data/secret.key`.
- The installation `.env` file, including the database password and deployment settings.

The command requires `age` on the host and a public age recipient in
`BACKUP_AGE_RECIPIENT` in `.env`. The matching private identity is not stored on
the server or in the backup. Keep that identity in an offline or managed secret
store. The archive and its output directory are created with owner-only
permissions. Temporary backup components are also protected and removed when
the command exits. The server is stopped briefly so the database and files are
captured at a consistent point; it is restarted automatically after success or
failure if it was running beforehand.

```sh
openv360 backup
openv360 backup /srv/openv360-backup-staging
```

Copy the resulting `.tar.gz.age` archive to encrypted off-host storage, such as
an access-controlled object-storage bucket with its own encryption and retention
policy. Do not treat the on-host copy as a disaster-recovery copy. Keep the age
private identity separately from both the server and backup location. Never
paste the private identity into shell history or logs.

## Restore procedure

Restoring replaces the target database, `/data`, and `.env`. First verify the
host and archive are the intended recovery target, and preserve an encrypted
backup of the target's current state if it contains anything needed. These
commands are destructive to the target Openv360 database and application data.

1. Install `age` and Docker Compose on the recovery host. Place the matching age
   private identity in a protected file outside the application directory. Copy
   the encrypted archive to a private staging directory.
2. Set restrictive permissions and decrypt the outer archive:

   ```sh
   umask 077
   work=$(mktemp -d)
   chmod 700 "$work"
   age --decrypt --identity /secure/path/backup.agekey \
     --output "$work/backup.tar.gz" /secure/path/openv360-<timestamp>.tar.gz.age
   tar -tzf "$work/backup.tar.gz"
   tar -xzf "$work/backup.tar.gz" -C "$work"
   ```

3. Decrypt the environment, database, and application data into the protected
   staging directory. The private key is read from the path; do not print it.

   ```sh
   age -d -i /secure/path/backup.agekey -o "$work/env" "$work/env.age"
   age -d -i /secure/path/backup.agekey -o "$work/postgres.dump" "$work/postgres.dump.age"
   age -d -i /secure/path/backup.agekey -o "$work/data.tar.gz" "$work/data.tar.gz.age"
   chmod 600 "$work/env" "$work/postgres.dump" "$work/data.tar.gz"
   ```

4. Place the recovered `.env` at the pinned application checkout as `.env` and
   ensure it is mode `600`. Start only PostgreSQL so Compose initializes or
   opens the target database using the recovered database password:

   ```sh
   install -m 600 "$work/env" /opt/openv360/.env
   cd /opt/openv360
   docker compose up -d db
   ```

5. Stop the application, recreate the database, and restore the custom dump:

   ```sh
   docker compose stop server
   docker compose exec -T db dropdb --if-exists -U worklens worklens
   docker compose exec -T db createdb -U worklens -O worklens worklens
   docker compose exec -T db pg_restore --exit-on-error --no-owner \
     -U worklens -d worklens < "$work/postgres.dump"
   ```

6. Replace `/data` from the backup, then start the application and Caddy:

   ```sh
   docker compose run --rm --no-deps -T server sh -c \
     'find /data -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + && tar -C /data -xzf -' \
     < "$work/data.tar.gz"
   docker compose up -d server caddy
   ```

7. Verify the server health endpoint, login, screenshots, settings, and SMTP
   secret decryption. Caddy certificate state is not included in this archive;
   with correct DNS and inbound ports it can obtain certificates again. Remove
   the plaintext staging directory securely according to the host's storage
   policy after recovery is accepted.

## Migration rollback limits

Openv360 applies ordered SQL migrations automatically during server startup.
The migration runner records successful migrations but does not provide
down-migrations. Returning to an older application image does not undo schema
changes and may make the old application incompatible. For a failed update,
restore the complete pre-update database, `/data`, and `.env` backup together;
restoring only the code is not a database rollback. Test recovery on a separate
host before relying on the backup. Retention sweeps permanently delete expired
rows and screenshot files; recovering swept data also requires a backup from
before the sweep.
