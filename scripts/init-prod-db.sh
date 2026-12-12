#!/usr/bin/env bash
# Idempotent PG19+pgvector provisioning for the non-superuser RLS app role.
set -euo pipefail
: "${PGHOST:=127.0.0.1}"
: "${PGUSER:=postgres}"
: "${PGPASSWORD:?set admin PGPASSWORD}"
: "${CS_DB:=cs}"
: "${CS_APP_USER:=cs_app}"
: "${CS_APP_PASSWORD:?set CS_APP_PASSWORD}"
export PGPASSWORD
if ! psql -h "$PGHOST" -U "$PGUSER" -d postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname='$CS_APP_USER'" | grep -q 1; then
  psql -h "$PGHOST" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c "CREATE ROLE \"$CS_APP_USER\" LOGIN PASSWORD '$CS_APP_PASSWORD'"
else
  psql -h "$PGHOST" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c "ALTER ROLE \"$CS_APP_USER\" WITH LOGIN PASSWORD '$CS_APP_PASSWORD'"
fi
psql -h "$PGHOST" -U "$PGUSER" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$CS_DB'" | grep -q 1 || createdb -h "$PGHOST" -U "$PGUSER" "$CS_DB"
psql -h "$PGHOST" -U "$PGUSER" -d "$CS_DB" -v ON_ERROR_STOP=1 <<SQL
CREATE EXTENSION IF NOT EXISTS vector;
GRANT CONNECT ON DATABASE "$CS_DB" TO "$CS_APP_USER";
GRANT USAGE, CREATE ON SCHEMA public TO "$CS_APP_USER";
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO "$CS_APP_USER";
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO "$CS_APP_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO "$CS_APP_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO "$CS_APP_USER";
SQL
echo "init-prod-db: ready ${CS_DB} for ${CS_APP_USER}"
