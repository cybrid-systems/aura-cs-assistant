package com.cybrid.csbench;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * The traditional sequential request path:
 *   persist segment -> sensitive words -> combination escalation rule
 *   -> sidecar embedding -> BM25 + pgvector + RRF -> mock/real LLM
 *   -> persist suggestion -> WebSocket update.
 */
@Component
public class Repo {
    private final Db db;
    private final EmbedClient embed;
    private final LlmClient llm;
    private final RuleModule rules;
    private final ObjectMapper mapper = new ObjectMapper();
    private final ConcurrentHashMap<String, Map<String, Object>> lastStage = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, AtomicInteger> versions = new ConcurrentHashMap<>();

    public Repo(Db db, EmbedClient embed, LlmClient llm, RuleModule rules) {
        this.db = db;
        this.embed = embed;
        this.llm = llm;
        this.rules = rules;
    }

    private static String stageKey(String tenant, String call) {
        return tenant + "|" + call;
    }

    public static final class SegmentResult {
        public final boolean stored;
        public final boolean duplicate;
        public final List<Map<String, Object>> alerts;
        public final List<Map<String, Object>> escalations;
        public final long rulesMs;
        SegmentResult(boolean stored, boolean duplicate, List<Map<String, Object>> alerts,
                      List<Map<String, Object>> escalations, long rulesMs) {
            this.stored = stored;
            this.duplicate = duplicate;
            this.alerts = alerts;
            this.escalations = escalations;
            this.rulesMs = rulesMs;
        }
    }

    public Map<String, Object> startSession(String tenant, String call, String agent, long startedAt) {
        return db.withTenant(tenant, c -> {
            c.update("INSERT INTO call_sessions (tenant_id, call_id, agent_id, state, started_at_ms) " +
                            "VALUES (?, ?, ?, 'active', ?) ON CONFLICT (tenant_id, call_id) DO NOTHING",
                    tenant, call, agent, startedAt);
            List<Map<String, Object>> rows = c.query(
                    "SELECT agent_id, state, started_at_ms FROM call_sessions WHERE tenant_id = ? AND call_id = ?",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("call_id", call);
                        m.put("agent_id", rs.getString(1));
                        m.put("state", rs.getString(2));
                        m.put("started_at_ms", rs.getLong(3));
                        return m;
                    }, tenant, call);
            return rows.isEmpty() ? null : rows.get(0);
        });
    }

    public Map<String, Object> endSession(String tenant, String call, long endedAt) {
        return db.withTenant(tenant, c -> {
            int n = c.update("UPDATE call_sessions SET state = 'closed', ended_at_ms = ? " +
                    "WHERE tenant_id = ? AND call_id = ?", endedAt, tenant, call);
            if (n == 0) return null;
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("call_id", call);
            m.put("state", "closed");
            m.put("ended_at_ms", endedAt);
            return m;
        });
    }

    public SegmentResult segment(String tenant, String call, int seg, String speaker, String text,
                                 long startMs, long endMs, boolean isFinal) {
        long t0 = System.currentTimeMillis();
        SegmentResult result = db.withTenant(tenant, c -> {
            List<String> state = c.query(
                    "SELECT state FROM call_sessions WHERE tenant_id = ? AND call_id = ?",
                    (rs, i) -> rs.getString(1), tenant, call);
            if (state.isEmpty()) return null;
            int inserted = c.update(
                    "INSERT INTO transcript_segments (tenant_id, call_id, segment_index, speaker, body, " +
                            "start_ms, end_ms, is_final) VALUES (?, ?, ?, ?, ?, ?, ?, ?) " +
                            "ON CONFLICT (tenant_id, call_id, segment_index) DO NOTHING",
                    tenant, call, seg, speaker, text, startMs, endMs, isFinal);
            if (inserted == 0) {
                return new SegmentResult(false, true, List.of(), List.of(), 0);
            }
            List<Map<String, Object>> alerts = new ArrayList<>();
            List<Map<String, Object>> escalations = new ArrayList<>();
            if (isFinal) {
                List<Map<String, Object>> wordHits = rules.matchWords(text);
                for (Map<String, Object> hit : wordHits) {
                    String word = String.valueOf(hit.get("word"));
                    Long prev = c.query(
                            "SELECT at_ms FROM alerts WHERE tenant_id = ? AND call_id = ? AND word = ? " +
                                    "ORDER BY at_ms DESC LIMIT 1",
                            (rs, i) -> rs.getLong(1), tenant, call, word).stream().findFirst().orElse(null);
                    if (prev != null && Math.abs(endMs - prev) < 300_000L) continue;
                    Number id = c.queryForObject(
                            "INSERT INTO alerts (tenant_id, call_id, segment_index, anchor_index, rule_id, " +
                                    "word, level, speaker, at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) RETURNING id",
                            Number.class, tenant, call, seg, seg, hit.get("rule_id"),
                            word, hit.get("level"), speaker, endMs);
                    Map<String, Object> a = new LinkedHashMap<>();
                    a.put("id", id == null ? 0 : id.longValue());
                    a.put("segment_index", seg);
                    a.put("anchor_index", seg);
                    a.put("word", word);
                    a.put("level", hit.get("level"));
                    a.put("speaker", speaker);
                    a.put("at_ms", endMs);
                    alerts.add(a);
                }
                int urgent = 0;
                for (Map<String, Object> a : alerts) {
                    if ("urgent".equals(a.get("level"))) urgent++;
                }
                escalations = rules.evaluate(text, seg, alerts.size(), speaker);
                for (Map<String, Object> esc : escalations) {
                    String tags = String.join(",", asStringList(esc.get("tags")));
                    c.update("INSERT INTO policy_escalations (tenant_id, call_id, segment_index, rule_name, " +
                                    "level, priority, tags, trace, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?::jsonb, ?) " +
                                    "ON CONFLICT (tenant_id, call_id, segment_index, rule_name) DO NOTHING",
                            tenant, call, seg, esc.get("rule"), esc.get("level"), esc.get("priority"),
                            tags, json(esc.get("trace")), System.currentTimeMillis());
                }
            }
            return new SegmentResult(true, false, alerts, escalations,
                    System.currentTimeMillis() - t0);
        });
        if (result == null || result.duplicate) return result;

        // Sequential slow path: vector search + LLM, all after the write transaction.
        if (isFinal && "customer".equals(speaker)) {
            String key = stageKey(tenant, call);
            int version = versions.computeIfAbsent(key, k -> new AtomicInteger()).incrementAndGet();
            long kb0 = System.currentTimeMillis();
            List<TextFeatures.Hit> hits = search(tenant, text, 3);
            insertRecommendations(tenant, call, seg, hits);
            long kbMs = System.currentTimeMillis() - kb0;

            long llm0 = System.currentTimeMillis();
            String context = recentContext(tenant, call);
            String knowledge = knowledgeText(hits);
            LlmClient.Result sug = llm.suggest(context, knowledge, text);
            long llmMs = System.currentTimeMillis() - llm0;
            insertSuggestion(tenant, call, seg, sug, hits);

            Map<String, Object> stage = new LinkedHashMap<>();
            stage.put("stage", "llm");
            stage.put("segment_index", seg);
            stage.put("version", version);
            stage.put("rules_ms", result.rulesMs);
            stage.put("kb_ms", kbMs);
            stage.put("llm_ms", llmMs);
            stage.put("total_ms", System.currentTimeMillis() - t0);
            lastStage.put(key, stage);
        }
        return result;
    }

    private static List<String> asStringList(Object v) {
        List<String> out = new ArrayList<>();
        if (v instanceof List<?> list) {
            for (Object x : list) if (x != null) out.add(String.valueOf(x));
        }
        return out;
    }

    public List<TextFeatures.Hit> search(String tenant, String query, int topK) {
        if (query == null || query.isBlank() || TextFeatures.features(query).isEmpty()) {
            return List.of();
        }
        float[] vec = embed.embed(query);
        return db.withTenant(tenant, c -> {
            List<TextFeatures.Doc> docs = c.query(
                    "SELECT c.doc_id, c.chunk_index, c.body, d.title, d.category " +
                            "FROM kb_chunks c JOIN kb_docs d ON d.tenant_id = c.tenant_id AND d.doc_id = c.doc_id " +
                            "WHERE c.tenant_id = ?",
                    (rs, i) -> new TextFeatures.Doc(rs.getString(1), rs.getInt(2), rs.getString(4),
                            rs.getString(3), rs.getString(5)), tenant);
            if (docs.isEmpty()) return List.of();
            List<TextFeatures.Hit> bm25 = TextFeatures.bm25Rank(query, docs, topK);
            List<TextFeatures.Hit> vecHits = new ArrayList<>();
            String vs = Db.vectorText(vec);
            vecHits.addAll(c.query(
                    "SELECT c.doc_id, c.chunk_index, c.body, d.title, d.category, (c.embedding <=> ?::vector) " +
                            "FROM kb_chunks c JOIN kb_docs d ON d.tenant_id = c.tenant_id AND d.doc_id = c.doc_id " +
                            "WHERE c.tenant_id = ? AND vector_dims(c.embedding) = ? " +
                            "ORDER BY c.embedding <=> ?::vector LIMIT ?",
                    (rs, i) -> TextFeatures.vecHit(rs.getString(1), rs.getInt(2), rs.getString(3),
                            rs.getString(4), rs.getString(5), rs.getDouble(6)),
                    vs, tenant, vec.length, vs, topK));
            List<TextFeatures.Hit> keepBm25 = new ArrayList<>();
            for (TextFeatures.Hit h : bm25) if (h.bm25Score > 0) keepBm25.add(h);
            List<TextFeatures.Hit> keepVec = new ArrayList<>();
            for (TextFeatures.Hit h : vecHits) if (h.vecScore >= 0.20) keepVec.add(h);
            return TextFeatures.rrfFuse(keepBm25, keepVec, topK);
        });
    }

    private void insertRecommendations(String tenant, String call, int seg, List<TextFeatures.Hit> hits) {
        if (hits.isEmpty()) return;
        db.withTenant(tenant, c -> {
            long now = System.currentTimeMillis();
            for (TextFeatures.Hit h : hits) {
                c.update("INSERT INTO kb_recommendations (tenant_id, call_id, doc_id, chunk_index, title, " +
                                "snippet, source, bm25_score, vec_score, score, segment_index, created_at_ms) " +
                                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) " +
                                "ON CONFLICT (tenant_id, call_id, doc_id, chunk_index) DO NOTHING",
                        tenant, call, h.docId, h.chunkIndex, h.title, h.snippet, h.source,
                        h.bm25Score, h.vecScore, h.score, seg, now);
            }
            return null;
        });
    }

    private void insertSuggestion(String tenant, String call, int seg, LlmClient.Result sug,
                                  List<TextFeatures.Hit> hits) {
        List<Map<String, Object>> refs = new ArrayList<>();
        for (TextFeatures.Hit h : hits) {
            Map<String, Object> r = new LinkedHashMap<>();
            r.put("doc_id", h.docId);
            r.put("chunk_index", h.chunkIndex);
            r.put("title", h.title);
            r.put("score", h.score);
            refs.add(r);
        }
        db.withTenant(tenant, c -> {
            c.update("INSERT INTO llm_suggestions (tenant_id, call_id, segment_index, source, model, body, " +
                            "created_at_ms, kb_refs, latency_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?::jsonb, ?)",
                    tenant, call, seg, sug.source, sug.model, sug.text, System.currentTimeMillis(),
                    json(refs), 0);
            return null;
        });
    }

    private String recentContext(String tenant, String call) {
        List<String> rows = db.withTenant(tenant, c -> c.query(
                "SELECT speaker, body FROM transcript_segments WHERE tenant_id = ? AND call_id = ? " +
                        "AND is_final ORDER BY segment_index DESC LIMIT 8",
                (rs, i) -> rs.getString(1) + ": " + rs.getString(2), tenant, call));
        Collections.reverse(rows);
        return String.join("\n", rows);
    }

    private static String knowledgeText(List<TextFeatures.Hit> hits) {
        StringBuilder sb = new StringBuilder();
        for (TextFeatures.Hit h : hits) {
            sb.append("- ").append(h.title).append(": ").append(h.snippet).append('\n');
        }
        return sb.toString();
    }

    public Map<String, Object> snapshot(String tenant, String call) {
        return db.withTenant(tenant, c -> {
            List<Map<String, Object>> sessions = c.query(
                    "SELECT state, started_at_ms, ended_at_ms FROM call_sessions WHERE tenant_id = ? AND call_id = ?",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("state", rs.getString(1));
                        m.put("started_at_ms", rs.getLong(2));
                        long ended = rs.getLong(3);
                        if (!rs.wasNull()) m.put("ended_at_ms", ended);
                        return m;
                    }, tenant, call);
            if (sessions.isEmpty()) return null;
            Map<String, Object> view = new LinkedHashMap<>();
            view.put("call_id", call);
            view.putAll(sessions.get(0));
            view.put("segments", c.query(
                    "SELECT segment_index, speaker, body, start_ms, end_ms, is_final " +
                            "FROM transcript_segments WHERE tenant_id = ? AND call_id = ? ORDER BY segment_index",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("segment_index", rs.getInt(1));
                        m.put("speaker", rs.getString(2));
                        m.put("text", rs.getString(3));
                        m.put("start_ms", rs.getLong(4));
                        m.put("end_ms", rs.getLong(5));
                        m.put("is_final", rs.getBoolean(6));
                        return m;
                    }, tenant, call));
            view.put("alerts", c.query(
                    "SELECT id, segment_index, anchor_index, word, level, speaker, at_ms FROM alerts " +
                            "WHERE tenant_id = ? AND call_id = ? ORDER BY id",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("id", rs.getLong(1));
                        m.put("segment_index", rs.getInt(2));
                        m.put("anchor_index", rs.getInt(3));
                        m.put("word", rs.getString(4));
                        m.put("level", rs.getString(5));
                        m.put("speaker", rs.getString(6));
                        m.put("at_ms", rs.getLong(7));
                        return m;
                    }, tenant, call));
            view.put("escalations", c.query(
                    "SELECT id, segment_index, rule_name, level, priority, tags, trace, created_at_ms " +
                            "FROM policy_escalations WHERE tenant_id = ? AND call_id = ? ORDER BY id DESC LIMIT 20",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("id", rs.getLong(1));
                        m.put("segment_index", rs.getInt(2));
                        m.put("rule", rs.getString(3));
                        m.put("level", rs.getString(4));
                        m.put("priority", rs.getInt(5));
                        m.put("tags", splitTags(rs.getString(6)));
                        m.put("trace", parseJson(rs.getString(7)));
                        m.put("created_at_ms", rs.getLong(8));
                        return m;
                    }, tenant, call));
            view.put("recommendations", c.query(
                    "SELECT r.id, r.doc_id, r.chunk_index, r.title, r.snippet, r.source, r.bm25_score, " +
                            "r.vec_score, r.score, r.segment_index, f.action FROM kb_recommendations r " +
                            "LEFT JOIN kb_feedback f ON f.tenant_id = r.tenant_id AND f.rec_id = r.id " +
                            "WHERE r.tenant_id = ? AND r.call_id = ? ORDER BY r.score DESC, r.id",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("id", rs.getLong(1));
                        m.put("doc_id", rs.getString(2));
                        m.put("chunk_index", rs.getInt(3));
                        m.put("title", rs.getString(4));
                        m.put("snippet", rs.getString(5));
                        m.put("source", rs.getString(6));
                        m.put("bm25_score", rs.getDouble(7));
                        m.put("vec_score", rs.getDouble(8));
                        m.put("score", rs.getDouble(9));
                        m.put("segment_index", rs.getInt(10));
                        m.put("feedback", rs.getString(11) == null ? "" : rs.getString(11));
                        return m;
                    }, tenant, call));
            view.put("suggestions", c.query(
                    "SELECT id, segment_index, source, model, body, created_at_ms, feedback, " +
                            "kb_refs::text, final_text FROM llm_suggestions WHERE tenant_id = ? AND call_id = ? " +
                            "ORDER BY id DESC LIMIT 5",
                    (rs, i) -> {
                        Map<String, Object> m = new LinkedHashMap<>();
                        m.put("id", rs.getLong(1));
                        m.put("segment_index", rs.getInt(2));
                        m.put("source", rs.getString(3));
                        m.put("model", rs.getString(4));
                        m.put("text", rs.getString(5));
                        m.put("created_at_ms", rs.getLong(6));
                        m.put("feedback", rs.getString(7));
                        m.put("refs", parseJson(rs.getString(8)));
                        m.put("final_text", rs.getString(9));
                        return m;
                    }, tenant, call));
            Map<String, Object> stage = lastStage.get(stageKey(tenant, call));
            if (stage != null) view.put("last_stage", stage);
            return view;
        });
    }

    /** Suggestions-only poll: the full snapshot re-queries segments, alerts,
     * escalations, recommendations and ticket state on every 20 ms poll. */
    public List<Map<String, Object>> suggestions(String tenant, String call) {
        return db.withTenant(tenant, c -> c.query(
                "SELECT id, segment_index, source, model, body, created_at_ms, feedback, " +
                        "kb_refs::text, final_text FROM llm_suggestions WHERE tenant_id = ? AND call_id = ? " +
                        "ORDER BY id DESC LIMIT 5",
                (rs, i) -> {
                    Map<String, Object> m = new LinkedHashMap<>();
                    m.put("id", rs.getLong(1));
                    m.put("segment_index", rs.getInt(2));
                    m.put("source", rs.getString(3));
                    m.put("model", rs.getString(4));
                    m.put("text", rs.getString(5));
                    m.put("created_at_ms", rs.getLong(6));
                    m.put("feedback", rs.getString(7));
                    m.put("refs", parseJson(rs.getString(8)));
                    m.put("final_text", rs.getString(9));
                    return m;
                }, tenant, call));
    }

    private String json(Object value) {
        try {
            return mapper.writeValueAsString(value);
        } catch (Exception e) {
            return "[]";
        }
    }

    private Object parseJson(String s) {
        if (s == null || s.isBlank()) return List.of();
        try {
            return mapper.readValue(s, Object.class);
        } catch (Exception e) {
            return List.of();
        }
    }

    private static List<String> splitTags(String s) {
        if (s == null || s.isBlank()) return List.of();
        return List.of(s.split(","));
    }
}
