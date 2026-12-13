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
INSERT INTO call_sessions (tenant_id,call_id,agent_id,state,started_at_ms) VALUES ('ta','ca','ag','active',1) ON CONFLICT DO NOTHING;
INSERT INTO policy_versions (tenant_id,version,sexpr,source,operator,created_at_ms)
  VALUES ('ta',1,'(policy-set (version 1))','check','ta',1) ON CONFLICT DO NOTHING;
INSERT INTO policy_audit (tenant_id,version,action,detail,operator,created_at_ms)
  VALUES ('ta',1,'save','check','ta',1);
INSERT INTO policy_escalations (tenant_id,call_id,segment_index,rule_name,level,priority,tags,trace,created_at_ms)
  VALUES ('ta','ca',0,'rls-rule','urgent',10,'x','[]',1) ON CONFLICT DO NOTHING;
DO $$ BEGIN
  IF (SELECT count(*) FROM call_sessions WHERE tenant_id = 'tb') <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: tenant B visible under A';
  END IF;
  IF (SELECT count(*) FROM policy_versions WHERE tenant_id = 'tb') <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: tenant B policy visible under A';
  END IF;
  IF (SELECT count(*) FROM policy_audit WHERE tenant_id = 'tb') <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: tenant B policy audit visible under A';
  END IF;
  IF (SELECT count(*) FROM policy_escalations WHERE tenant_id = 'tb') <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: tenant B policy escalation visible under A';
  END IF;
  BEGIN
    INSERT INTO call_sessions (tenant_id,call_id,agent_id,state,started_at_ms) VALUES ('tb','cb','ag','active',1);
    RAISE EXCEPTION 'RLS FAIL: cross-tenant insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'cross-tenant insert denied';
  END;
  BEGIN
    INSERT INTO policy_versions (tenant_id,version,sexpr,source,operator,created_at_ms)
      VALUES ('tb',1,'(policy-set (version 1))','check','tb',1);
    RAISE EXCEPTION 'RLS FAIL: cross-tenant policy insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'cross-tenant policy insert denied';
  END;
  BEGIN
    INSERT INTO policy_escalations (tenant_id,call_id,segment_index,rule_name,level,priority,tags,trace,created_at_ms)
      VALUES ('tb','cb',0,'rls-rule','urgent',10,'x','[]',1) ON CONFLICT DO NOTHING;
    RAISE EXCEPTION 'RLS FAIL: cross-tenant escalation insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'cross-tenant escalation insert denied';
  END;
END $$;
COMMIT;
SELECT set_config('app.tenant_id','',false);
DO $$ BEGIN
  IF (SELECT count(*) FROM call_sessions) <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: rows visible with no tenant setting';
  END IF;
  IF (SELECT count(*) FROM policy_versions) <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: policy visible with no tenant setting';
  END IF;
  IF (SELECT count(*) FROM policy_audit) <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: policy audit visible with no tenant setting';
  END IF;
  IF (SELECT count(*) FROM policy_escalations) <> 0 THEN
    RAISE EXCEPTION 'RLS FAIL: policy escalation visible with no tenant setting';
  END IF;
END $$;
SELECT rolname, rolsuper FROM pg_roles WHERE rolname = current_user;
SQL
echo "rls ok"
