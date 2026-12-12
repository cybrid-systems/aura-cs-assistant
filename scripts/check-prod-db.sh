#!/usr/bin/env bash
# Idempotent init check: non-superuser role, database, pgvector. Cleans up.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
: "${PGHOST:=127.0.0.1}" "${PGPORT:=5432}" "${PGUSER:=aura}" "${PGPASSWORD:=aura}"
export PGHOST PGPORT PGUSER PGPASSWORD
DB="${CS_CHECK_DB:-cs_prod_check}"
USER="${CS_CHECK_USER:-cs_prod_check_app}"
PASS="check-pass-${RANDOM}${RANDOM}"
cleanup() {
  psql -h "$PGHOST" -U "$PGUSER" -d postgres -c "DROP DATABASE IF EXISTS \"$DB\"" >/dev/null 2>&1 || true
  psql -h "$PGHOST" -U "$PGUSER" -d postgres -c "DROP ROLE IF EXISTS \"$USER\"" >/dev/null 2>&1 || true
}
trap cleanup EXIT
CS_DB="$DB" CS_APP_USER="$USER" CS_APP_PASSWORD="$PASS" bash scripts/init-prod-db.sh >/tmp/check-prod-db.1
CS_DB="$DB" CS_APP_USER="$USER" CS_APP_PASSWORD="$PASS" bash scripts/init-prod-db.sh >/tmp/check-prod-db.2
role="$(psql -h "$PGHOST" -U "$PGUSER" -d postgres -tAc "SELECT rolsuper || ':' || rolcanlogin FROM pg_roles WHERE rolname='$USER'")"
[ "$role" = "false:true" ] || { echo "role is $role" >&2; exit 1; }
ext="$(psql -h "$PGHOST" -U "$PGUSER" -d "$DB" -tAc "SELECT extname FROM pg_extension WHERE extname='vector'")"
[ "$ext" = "vector" ] || { echo "vector extension missing" >&2; exit 1; }
echo "prod-db init ok (twice, cs_app non-superuser)"
