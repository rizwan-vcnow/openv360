#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"
OUT_DIR=${1:-"$ROOT_DIR/backups"}

command -v age >/dev/null 2>&1 || { echo "age is required for encrypted backups" >&2; exit 1; }
[[ -r .env ]] || { echo ".env is required to create a complete backup" >&2; exit 1; }
recipient=$(sed -n 's/^BACKUP_AGE_RECIPIENT=//p' .env | tail -n 1)
recipient=${recipient#\"}; recipient=${recipient%\"}
[[ -n "$recipient" ]] || { echo "set BACKUP_AGE_RECIPIENT in .env before backing up" >&2; exit 1; }
printf '' | age --encrypt --recipient "$recipient" >/dev/null

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"
stage=$(mktemp -d)
chmod 700 "$stage"
partial=""
server_was_running=0
finish() {
  result=$?
  if (( server_was_running )); then
    docker compose start server >/dev/null || result=1
  fi
  rm -rf "$stage"
  if [[ -n "$partial" ]]; then rm -f "$partial"; fi
  exit "$result"
}
trap finish EXIT

if docker compose ps --status running --services | grep -qx server; then
  server_was_running=1
  docker compose stop server >/dev/null
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
docker compose exec -T db pg_dump -U worklens -d worklens --format=custom \
  | age --encrypt --recipient "$recipient" --output "$stage/postgres.dump.age"
docker compose run --rm --no-deps -T server tar -C /data -czf - . \
  | age --encrypt --recipient "$recipient" --output "$stage/data.tar.gz.age"
age --encrypt --recipient "$recipient" --output "$stage/env.age" .env

destination="$OUT_DIR/openv360-$stamp.tar.gz.age"
candidate="$destination.partial"
[[ ! -e "$destination" && ! -e "$candidate" ]] || { echo "backup path already exists; retry in a new second or choose another output directory" >&2; exit 1; }
partial=$candidate
tar -C "$stage" -czf - . | age --encrypt --recipient "$recipient" --output "$partial"
chmod 600 "$partial"
mv "$partial" "$destination"
echo "Encrypted backup created: $destination"
echo "Copy it to approved off-host storage; keep the matching age private key separately."
