package com.cybrid.csbench;

import jakarta.annotation.PostConstruct;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Function;

/**
 * PostgreSQL access with the same FORCE RLS tenant contract as the Aura app.
 * Every request runs in a transaction with app.tenant_id/app.admin set via
 * SET LOCAL-equivalent set_config(..., true), so the app role stays non-superuser.
 */
@Component
public class Db {
    private final JdbcTemplate jdbc;
    private final TransactionTemplate tx;
    private final EmbedClient embed;
    private volatile boolean ready = false;

    public Db(JdbcTemplate jdbc, PlatformTransactionManager txManager, EmbedClient embed) {
        this.jdbc = jdbc;
        this.tx = new TransactionTemplate(txManager);
        this.embed = embed;
    }

    public boolean ready() {
        return ready;
    }

    public <T> T withTenant(String tenant, Function<JdbcTemplate, T> fn) {
        return tx.execute(status -> {
            jdbc.queryForObject("SELECT set_config('app.tenant_id', ?, true)", String.class, tenant);
            jdbc.queryForObject("SELECT set_config('app.admin', '0', true)", String.class);
            return fn.apply(jdbc);
        });
    }

    public <T> T withAdmin(Function<JdbcTemplate, T> fn) {
        return tx.execute(status -> {
            jdbc.queryForObject("SELECT set_config('app.tenant_id', '', true)", String.class);
            jdbc.queryForObject("SELECT set_config('app.admin', '1', true)", String.class);
            return fn.apply(jdbc);
        });
    }

    @PostConstruct
    public void init() {
        try {
            ensureSchema();
            if (Config.SEED) {
                seed();
            }
            // The sidecar is started before the JVM by run.sh/bench script.
            ready = embed.ready();
        } catch (Exception e) {
            throw new IllegalStateException("baseline initialization failed", e);
        }
    }

    private void ensureSchema() {
        for (String sql : schema()) {
            jdbc.execute(sql);
        }
    }

    private void seed() {
        withAdmin(c -> {
            c.update("INSERT INTO tenants (id, name) VALUES (?, ?) ON CONFLICT (id) DO NOTHING",
                    Config.TENANT, Config.TENANT);
            return null;
        });
        withTenant(Config.TENANT, c -> {
            Integer rules = c.queryForObject(
                    "SELECT count(*) FROM alert_rules WHERE tenant_id = ?", Integer.class, Config.TENANT);
            if (rules != null && rules == 0) {
                Object[][] words = {
                        {"投诉", "important", "sensitive"},
                        {"315", "important", "sensitive"},
                        {"媒体曝光", "important", "sensitive"},
                        {"法律诉讼", "important", "sensitive"},
                        {"退款", "important", "sensitive"}
                };
                for (Object[] w : words) {
                    c.update("INSERT INTO alert_rules (tenant_id, word, level, group_name, enabled) " +
                                    "VALUES (?, ?, ?, ?, TRUE)",
                            Config.TENANT, w[0], w[1], w[2]);
                }
            }
            Integer docs = c.queryForObject(
                    "SELECT count(*) FROM kb_docs WHERE tenant_id = ?", Integer.class, Config.TENANT);
            if (docs != null && docs >= 40) {
                return null;
            }
            for (int i = 0; i < 40; i++) {
                String docId = "bench-doc-" + i;
                String title = "合成知识 " + i;
                String content = "客户咨询退款、安装和保修。合成条目 " + i +
                        "，退款三个工作日到账，安装前确认地址和型号。";
                // Same title+"\n"+body text Aura's aura-onnx path embeds.
                float[] vec = embed.embed(title + "\n" + content);
                long now = System.currentTimeMillis();
                int n = c.update(
                        "INSERT INTO kb_docs (tenant_id, doc_id, title, category, content, tags, " +
                                "updated_at_ms, version, updated_by) VALUES (?, ?, ?, ?, ?, ?, ?, 1, 'seed') " +
                                "ON CONFLICT (tenant_id, doc_id) DO NOTHING",
                        Config.TENANT, docId, title, "压测", content, "压测,退款,安装", now);
                if (n > 0) {
                    c.update("INSERT INTO kb_chunks (tenant_id, doc_id, chunk_index, body, section_path, embedding) " +
                                    "VALUES (?, ?, 0, ?, '', ?::vector)",
                            Config.TENANT, docId, content, vectorText(vec));
                }
            }
            return null;
        });
    }

    public static String vectorText(float[] v) {
        StringBuilder sb = new StringBuilder(v.length * 12 + 2);
        sb.append('[');
        for (int i = 0; i < v.length; i++) {
            if (i > 0) sb.append(',');
            sb.append(v[i]);
        }
        sb.append(']');
        return sb.toString();
    }

    private static List<String> schema() {
        List<String> s = new ArrayList<>();
        s.add("CREATE TABLE IF NOT EXISTS tenants (id TEXT PRIMARY KEY, name TEXT NOT NULL)");
        s.add("CREATE TABLE IF NOT EXISTS call_sessions (" +
                "tenant_id TEXT NOT NULL REFERENCES tenants (id), call_id TEXT NOT NULL, " +
                "agent_id TEXT NOT NULL, state TEXT NOT NULL, started_at_ms BIGINT NOT NULL, " +
                "ended_at_ms BIGINT, last_activity_ms BIGINT NOT NULL DEFAULT 0, " +
                "PRIMARY KEY (tenant_id, call_id))");
        s.add("CREATE TABLE IF NOT EXISTS transcript_segments (" +
                "tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, segment_index INT NOT NULL, " +
                "speaker TEXT NOT NULL, body TEXT NOT NULL, start_ms BIGINT NOT NULL, " +
                "end_ms BIGINT NOT NULL, is_final BOOLEAN NOT NULL, " +
                "PRIMARY KEY (tenant_id, call_id, segment_index), " +
                "FOREIGN KEY (tenant_id, call_id) REFERENCES call_sessions (tenant_id, call_id))");
        s.add("CREATE TABLE IF NOT EXISTS alert_rules (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, word TEXT NOT NULL, " +
                "level TEXT NOT NULL, group_name TEXT NOT NULL, enabled BOOLEAN NOT NULL DEFAULT TRUE, " +
                "UNIQUE (tenant_id, word))");
        s.add("CREATE TABLE IF NOT EXISTS alerts (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, " +
                "segment_index INT NOT NULL, anchor_index INT NOT NULL, rule_id BIGINT, " +
                "word TEXT NOT NULL, level TEXT NOT NULL, speaker TEXT NOT NULL, at_ms BIGINT NOT NULL, " +
                "FOREIGN KEY (tenant_id, call_id) REFERENCES call_sessions (tenant_id, call_id))");
        s.add("CREATE TABLE IF NOT EXISTS rule_audit (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, action TEXT NOT NULL, " +
                "word TEXT, detail TEXT NOT NULL, created_at_ms BIGINT NOT NULL)");
        s.add("CREATE TABLE IF NOT EXISTS kb_docs (" +
                "tenant_id TEXT NOT NULL REFERENCES tenants (id), doc_id TEXT NOT NULL, " +
                "title TEXT NOT NULL, category TEXT NOT NULL DEFAULT '', content TEXT NOT NULL, " +
                "tags TEXT NOT NULL DEFAULT '', updated_at_ms BIGINT NOT NULL, " +
                "version INT NOT NULL DEFAULT 1, updated_by TEXT NOT NULL DEFAULT '', " +
                "PRIMARY KEY (tenant_id, doc_id))");
        s.add("CREATE TABLE IF NOT EXISTS kb_chunks (" +
                "tenant_id TEXT NOT NULL, doc_id TEXT NOT NULL, chunk_index INT NOT NULL, " +
                "body TEXT NOT NULL, section_path TEXT NOT NULL DEFAULT '', embedding vector NOT NULL, " +
                "PRIMARY KEY (tenant_id, doc_id, chunk_index), " +
                "FOREIGN KEY (tenant_id, doc_id) REFERENCES kb_docs (tenant_id, doc_id) ON DELETE CASCADE)");
        s.add("CREATE TABLE IF NOT EXISTS kb_recommendations (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, " +
                "doc_id TEXT NOT NULL, chunk_index INT NOT NULL, title TEXT NOT NULL, snippet TEXT NOT NULL, " +
                "source TEXT NOT NULL, bm25_score DOUBLE PRECISION NOT NULL, " +
                "vec_score DOUBLE PRECISION NOT NULL, score DOUBLE PRECISION NOT NULL, " +
                "segment_index INT NOT NULL, created_at_ms BIGINT NOT NULL, " +
                "UNIQUE (tenant_id, call_id, doc_id, chunk_index), " +
                "FOREIGN KEY (tenant_id, call_id) REFERENCES call_sessions (tenant_id, call_id))");
        s.add("CREATE TABLE IF NOT EXISTS kb_feedback (" +
                "tenant_id TEXT NOT NULL, rec_id BIGINT NOT NULL REFERENCES kb_recommendations (id) ON DELETE CASCADE, " +
                "action TEXT NOT NULL, final_text TEXT NOT NULL DEFAULT '', created_at_ms BIGINT NOT NULL, " +
                "PRIMARY KEY (tenant_id, rec_id))");
        s.add("CREATE TABLE IF NOT EXISTS llm_suggestions (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, " +
                "segment_index INT NOT NULL, source TEXT NOT NULL, model TEXT NOT NULL, " +
                "body TEXT NOT NULL, created_at_ms BIGINT NOT NULL, " +
                "feedback TEXT NOT NULL DEFAULT '', kb_refs JSONB NOT NULL DEFAULT '[]', " +
                "final_text TEXT NOT NULL DEFAULT '', feedback_at_ms BIGINT NOT NULL DEFAULT 0, " +
                "latency_ms INT NOT NULL DEFAULT 0, " +
                "FOREIGN KEY (tenant_id, call_id) REFERENCES call_sessions (tenant_id, call_id))");
        s.add("CREATE TABLE IF NOT EXISTS policy_escalations (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, " +
                "segment_index INT NOT NULL, rule_name TEXT NOT NULL, level TEXT NOT NULL, " +
                "priority INT NOT NULL DEFAULT 0, tags TEXT NOT NULL DEFAULT '', " +
                "trace JSONB NOT NULL DEFAULT '[]', created_at_ms BIGINT NOT NULL, " +
                "UNIQUE (tenant_id, call_id, segment_index, rule_name))");
        s.add("CREATE TABLE IF NOT EXISTS risk_events (" +
                "id BIGSERIAL PRIMARY KEY, tenant_id TEXT NOT NULL, call_id TEXT NOT NULL, " +
                "rule_key TEXT NOT NULL, level TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '', " +
                "status TEXT NOT NULL DEFAULT 'open', created_at_ms BIGINT NOT NULL, " +
                "handled_by TEXT NOT NULL DEFAULT '', handled_at_ms BIGINT NOT NULL DEFAULT 0, " +
                "UNIQUE (tenant_id, call_id, rule_key))");
        s.add("CREATE INDEX IF NOT EXISTS idx_segments_call ON transcript_segments (tenant_id, call_id, segment_index)");
        s.add("CREATE INDEX IF NOT EXISTS idx_kb_chunks_tenant ON kb_chunks (tenant_id)");
        s.add("CREATE INDEX IF NOT EXISTS idx_kb_rec_call ON kb_recommendations (tenant_id, call_id, id)");
        s.add("CREATE INDEX IF NOT EXISTS idx_llm_suggestions_call ON llm_suggestions (tenant_id, call_id, id)");
        s.add("CREATE INDEX IF NOT EXISTS idx_policy_esc_call ON policy_escalations (tenant_id, call_id, id DESC)");
        String[] tables = {
                "call_sessions", "transcript_segments", "alert_rules", "alerts", "rule_audit",
                "kb_docs", "kb_chunks", "kb_recommendations", "kb_feedback", "llm_suggestions",
                "policy_escalations", "risk_events"
        };
        for (String t : tables) {
            s.add("ALTER TABLE " + t + " ENABLE ROW LEVEL SECURITY");
            s.add("ALTER TABLE " + t + " FORCE ROW LEVEL SECURITY");
            s.add("DROP POLICY IF EXISTS tenant_isolation ON " + t);
            s.add("CREATE POLICY tenant_isolation ON " + t +
                    " USING (current_setting('app.admin', true) = '1' OR tenant_id = current_setting('app.tenant_id', true))" +
                    " WITH CHECK (current_setting('app.admin', true) = '1' OR tenant_id = current_setting('app.tenant_id', true))");
        }
        return s;
    }
}
