#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT_DIR"
[[ ! -e .env ]] || { echo "refusing to replace an existing .env in the checkout" >&2; exit 1; }

WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/openv360-backup-validation.XXXXXX")
BACKUP_PROJECT="openv360-backup-validation-${GITHUB_RUN_ID:-local}"
RESTORE_PROJECT="openv360-restore-validation-${GITHUB_RUN_ID:-local}"
cleanup() {
  result=$?
  trap - EXIT
  docker compose -p "$RESTORE_PROJECT" down --volumes --remove-orphans >/dev/null 2>&1 || true
  docker compose -p "$BACKUP_PROJECT" down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -f "$ROOT_DIR/.env"
  rm -rf "$WORK"
  exit "$result"
}
trap cleanup EXIT

identity="$WORK/age-test-identity.txt"
age-keygen -o "$identity" >/dev/null 2>&1
chmod 600 "$identity"
recipient=$(age-keygen -y "$identity")
[[ "$recipient" =~ ^age1[023456789acdefghjklmnpqrstuvwxyz]{58}$ ]] || { echo "age test recipient has an unexpected format" >&2; exit 1; }

cat > .env <<ENV
POSTGRES_PASSWORD=openv360-backup-validation-only
BACKUP_AGE_RECIPIENT=$recipient
OPENV360_RETENTION_DAYS=30
SERVER_BIND=127.0.0.1
OPENV360_TEST_ENV_MARKER=backup-restore-validation
ENV
chmod 600 .env
cmp -s .env <(printf '%s\n' \
  'POSTGRES_PASSWORD=openv360-backup-validation-only' \
  "BACKUP_AGE_RECIPIENT=$recipient" \
  'OPENV360_RETENTION_DAYS=30' \
  'SERVER_BIND=127.0.0.1' \
  'OPENV360_TEST_ENV_MARKER=backup-restore-validation')

export COMPOSE_PROJECT_NAME="$BACKUP_PROJECT"
docker compose build server
docker compose up -d db
for attempt in $(seq 1 60); do
  if docker compose exec -T db pg_isready -U worklens -d worklens >/dev/null 2>&1; then break; fi
  if (( attempt == 60 )); then echo "disposable PostgreSQL did not become ready" >&2; exit 1; fi
  sleep 1
done

docker compose exec -T db psql -v ON_ERROR_STOP=1 -U worklens -d worklens \
  -c "CREATE TABLE public.backup_validation_records (id text PRIMARY KEY, payload text NOT NULL); INSERT INTO public.backup_validation_records VALUES ('synthetic-record-1', 'restored-from-encrypted-backup');" >/dev/null

printf '%s' 'synthetic-age-test-secret-key-material' > "$WORK/secret-key.expected"
printf '%s' 'synthetic-screenshot-payload' > "$WORK/screenshot.expected"
docker compose run --rm --no-deps -T server sh -eu -c \
  'mkdir -p /data/screenshots; printf %s synthetic-age-test-secret-key-material > /data/secret.key; printf %s synthetic-screenshot-payload > /data/screenshots/validation.png'

mkdir -p "$WORK/backups"
bash deploy/backup.sh "$WORK/backups"
mapfile -t archives < <(find "$WORK/backups" -maxdepth 1 -type f -name 'openv360-*.tar.gz.age' -print)
(( ${#archives[@]} == 1 )) || { echo "expected exactly one encrypted backup archive" >&2; exit 1; }
archive=${archives[0]}
head -c 128 "$archive" | grep -aq '^age-encryption.org/v1' || { echo "backup does not have the age encryption envelope" >&2; exit 1; }

# Decrypting with the separately held test identity authenticates the outer
# archive. The identity remains in the private runner temp directory and is
# never included in the archive or uploaded as an artifact.
age --decrypt --identity "$identity" --output "$WORK/backup.tar.gz" "$archive"
tar -tzf "$WORK/backup.tar.gz" > "$WORK/archive-members.txt"
grep -Eq '(^|/)postgres\.dump\.age$' "$WORK/archive-members.txt"
grep -Eq '(^|/)data\.tar\.gz\.age$' "$WORK/archive-members.txt"
grep -Eq '(^|/)env\.age$' "$WORK/archive-members.txt"
if grep -Eq '(^|/)(\.env|env|age-test-identity\.txt)$' "$WORK/archive-members.txt"; then
  echo "backup contains plaintext environment or recovery identity" >&2
  exit 1
fi
tar -xzf "$WORK/backup.tar.gz" -C "$WORK"
age --decrypt --identity "$identity" --output "$WORK/postgres.dump" "$WORK/postgres.dump.age"
age --decrypt --identity "$identity" --output "$WORK/data.tar.gz" "$WORK/data.tar.gz.age"
age --decrypt --identity "$identity" --output "$WORK/recovered.env" "$WORK/env.age"
chmod 600 "$WORK/postgres.dump" "$WORK/data.tar.gz" "$WORK/recovered.env"
cmp -s .env "$WORK/recovered.env"
docker compose exec -T db pg_restore --list < "$WORK/postgres.dump" > "$WORK/postgres-list.txt"
grep -q 'backup_validation_records' "$WORK/postgres-list.txt"
tar -tzf "$WORK/data.tar.gz" > "$WORK/data-members.txt"
grep -Eq '(^|/)secret\.key$' "$WORK/data-members.txt"
grep -Eq '(^|/)screenshots/validation\.png$' "$WORK/data-members.txt"
[[ $(stat -c '%a' "$identity") == 600 ]]
echo "PASS age encryption, private recovery-key handling, and archive membership"

# Replace the checkout's test environment with the recovered copy so the clean
# restore Compose project consumes only recovered deployment configuration.
rm -f .env
install -m 600 "$WORK/recovered.env" .env
cmp -s .env "$WORK/recovered.env"

docker compose -p "$RESTORE_PROJECT" up -d db
for attempt in $(seq 1 60); do
  if docker compose -p "$RESTORE_PROJECT" exec -T db pg_isready -U worklens -d worklens >/dev/null 2>&1; then break; fi
  if (( attempt == 60 )); then echo "clean restore PostgreSQL did not become ready" >&2; exit 1; fi
  sleep 1
done
docker compose -p "$RESTORE_PROJECT" exec -T db pg_restore --exit-on-error --no-owner \
  -U worklens -d worklens < "$WORK/postgres.dump"
restored_record=$(docker compose -p "$RESTORE_PROJECT" exec -T db psql -v ON_ERROR_STOP=1 \
  -U worklens -d worklens -Atc "SELECT payload FROM backup_validation_records WHERE id = 'synthetic-record-1'")
[[ "$restored_record" == "restored-from-encrypted-backup" ]] || { echo "restored PostgreSQL record did not match" >&2; exit 1; }

docker compose -p "$RESTORE_PROJECT" run --rm --no-deps -T server sh -eu -c 'tar -C /data -xzf -' < "$WORK/data.tar.gz"
docker compose -p "$RESTORE_PROJECT" run --rm --no-deps -T server sh -eu -c \
  'test -f /data/secret.key && test -s /data/screenshots/validation.png'
restored_secret_hash=$(docker compose -p "$RESTORE_PROJECT" run --rm --no-deps -T server sh -c 'sha256sum /data/secret.key' | awk '{print $1}')
restored_screenshot_hash=$(docker compose -p "$RESTORE_PROJECT" run --rm --no-deps -T server sh -c 'sha256sum /data/screenshots/validation.png' | awk '{print $1}')
[[ "$restored_secret_hash" == "$(sha256sum "$WORK/secret-key.expected" | awk '{print $1}')" ]]
[[ "$restored_screenshot_hash" == "$(sha256sum "$WORK/screenshot.expected" | awk '{print $1}')" ]]
echo "PASS clean restore: PostgreSQL sentinel, /data/secret.key, and screenshot content recovered"
echo "PASS recovered .env matches the disposable test environment"
