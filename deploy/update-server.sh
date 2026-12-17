#!/usr/bin/env bash
set -euo pipefail

valid_ref() {
  [[ "$1" =~ ^(v?[0-9]+\.[0-9]+\.[0-9]+|[0-9a-fA-F]{40})$ ]]
}

if [[ "${1:-}" == "--validate-ref" ]]; then
  ref=${2:-}
  valid_ref "$ref" || { echo "ref must be a version tag or full 40-character commit SHA" >&2; exit 2; }
  exit 0
fi

ref=${1:-}
valid_ref "$ref" || { echo "usage: openv360 update <version-tag-or-full-commit-sha>" >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ -d .git ]] || { echo "pinned updates require a Git checkout" >&2; exit 1; }
[[ -f .env ]] || { echo "pinned updates require the installation .env file" >&2; exit 1; }
git status --porcelain | grep -q . && { echo "checkout has local changes; refusing update" >&2; exit 1; }

if [[ -t 0 ]]; then
  read -r -p "Confirm an encrypted backup has been copied off-host before this update (type YES): " confirmation
  [[ "$confirmation" == "YES" ]] || { echo "update cancelled" >&2; exit 1; }
else
  [[ "${OPENV360_OFFHOST_BACKUP_CONFIRMED:-}" == "yes" ]] \
    || { echo "non-interactive update requires OPENV360_OFFHOST_BACKUP_CONFIRMED=yes after off-host backup verification" >&2; exit 1; }
fi

git fetch -q --tags origin "$ref"
target=$(git rev-parse 'FETCH_HEAD^{commit}')
previous=$(git rev-parse HEAD)
git checkout -q --detach "$target"
healthy=0
if docker compose up -d --build --remove-orphans; then
  for _ in $(seq 1 90); do
    # This endpoint performs SELECT 1 before returning success, so a healthy
    # HTTP listener with a disconnected PostgreSQL database cannot pass.
    if curl -fsS http://127.0.0.1:8080/api/health >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 2
  done
fi
if (( ! healthy )); then
  git checkout -q --detach "$previous"
  docker compose up -d --build --remove-orphans
  echo "update failed health validation; code returned to $previous. Database migrations may require restore from the pre-update backup." >&2
  exit 1
fi
if grep -q '^OPENV360_REF=' .env; then
  sed -i "s/^OPENV360_REF=.*/OPENV360_REF=$target/" .env
else
  printf '\nOPENV360_REF=%s\n' "$target" >> .env
fi
chmod 600 .env
echo "Updated to $target and passed the HTTP and PostgreSQL health check. Verify application behavior and retain the off-host pre-update backup."
