#!/usr/bin/env bash
# 非 superuser 业务角色的 RLS 隔离。需要已建好 schema 的 PGDATABASE 和
# cs_app(NOSUPERUSER)角色;纯合成 SQL,不写真实数据。
set -euo pipefail
export PGPASSWORD="${PGPASSWORD:-cs_app}"
psql -v ON_ERROR_STOP=1 -h "${PGHOST:-127.0.0.1}" -p "${PGPORT:-5432}" \
  -U "${PGUSER:-cs_app}" -d "${PGDATABASE:-cs_rls}" <<'SQL'
INSERT INTO tenants (id,name) VALUES ('ta','A'),('tb','B') ON CONFLICT DO NOTHING;
BEGIN;
SELECT set_config('app.tenant_id','ta',true), set_config('app.admin','0',true);
INSERT INTO call_sessions (tenant_id,call_id,agent_id,state,started_at_ms) VALUES ('ta','ca','ag','active',1);
DO $$ BEGIN
  IF (SELECT count(*) FROM call_sessions WHERE tenant_id = 'tb') <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: tenant B visible under A';
  END IF;
  BEGIN
    INSERT INTO call_sessions (tenant_id,call_id,agent_id,state,started_at_ms) VALUES ('tb','cb','ag','active',1);
    RAISE EXCEPTION 'RLS FAIL: cross-tenant insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'cross-tenant insert denied';
  END;
END $$;
COMMIT;
SELECT set_config('app.tenant_id','',false);
DO $$ BEGIN
  IF (SELECT count(*) FROM call_sessions) <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: rows visible with no tenant setting';
  END IF;
END $$;
SELECT rolname, rolsuper FROM pg_roles WHERE rolname = current_user;
SQL
echo "rls ok"
