package com.cybrid.csbench;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import jakarta.annotation.PostConstruct;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.io.InputStream;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Standard Java rules module: data-driven sensitive words plus a small, safe
 * JSON predicate DSL for combination escalation rules.  The predicate
 * evaluator mirrors the whitelist in lib/policy/sexpr.aura (and / or / not /
 * comparisons / contains / contains-any / in) without eval or reflection.
 *
 * Rules are packaged into the jar; changing one follows the normal Java
 * production flow: edit -> mvn package -> restart.  The benchmark script
 * measures that whole path, not a hidden hot reload.
 */
@Component
public class RuleModule {
    public static final class WordRule {
        public final long id;
        public final String word;
        public final String level;
        public final String group;
        WordRule(long id, String word, String level, String group) {
            this.id = id;
            this.word = word;
            this.level = level;
            this.group = group;
        }
    }

    private static final class EscRule {
        final String name;
        final JsonNode when;
        final String level;
        final int priority;
        final List<String> tags;
        final List<Map<String, Object>> actions;
        EscRule(String name, JsonNode when, String level, int priority,
                List<String> tags, List<Map<String, Object>> actions) {
            this.name = name;
            this.when = when;
            this.level = level;
            this.priority = priority;
            this.tags = tags;
            this.actions = actions;
        }
    }

    public static final class Ctx {
        public String text = "";
        public int segment;
        public int hits;
        public int urgentHits;
        public int textLength;
        public String speaker = "";
    }

    private final Db db;
    private final ObjectMapper mapper = new ObjectMapper();
    private volatile List<WordRule> words = List.of();
    private volatile List<EscRule> escalations = List.of();
    private volatile int version = 0;

    public RuleModule(Db db) {
        this.db = db;
    }

    @PostConstruct
    public void reload() {
        words = loadWords();
        loadEscalations();
    }

    public List<WordRule> words() {
        return words;
    }

    public int version() {
        return version;
    }

    private List<WordRule> loadWords() {
        try {
            return db.withTenant(Config.TENANT, c -> c.query(
                    "SELECT id, word, level, group_name FROM alert_rules WHERE tenant_id = ? AND enabled ORDER BY id",
                    (rs, i) -> new WordRule(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getString(4)),
                    Config.TENANT));
        } catch (Exception e) {
            return List.of();
        }
    }

    private void loadEscalations() {
        try (InputStream in = new ClassPathResource("rules/escalation.json").getInputStream()) {
            JsonNode root = mapper.readTree(in);
            version = root.path("version").asInt(0);
            List<EscRule> out = new ArrayList<>();
            JsonNode arr = root.get("escalations");
            if (arr != null && arr.isArray()) {
                for (JsonNode n : arr) {
                    String name = n.path("name").asText("");
                    JsonNode when = n.get("when");
                    if (name.isEmpty() || when == null) continue;
                    String level = "";
                    int priority = 0;
                    List<String> tags = new ArrayList<>();
                    List<Map<String, Object>> actions = new ArrayList<>();
                    JsonNode then = n.get("then");
                    if (then != null && then.isArray()) {
                        for (JsonNode a : then) {
                            if (a.has("escalate")) {
                                level = a.get("escalate").asText("");
                                actions.add(Map.of("kind", "escalate", "level", level));
                            } else if (a.has("tag")) {
                                String tag = a.get("tag").asText("");
                                tags.add(tag);
                                actions.add(Map.of("kind", "tag", "tag", tag));
                            } else if (a.has("priority")) {
                                priority = a.get("priority").asInt(0);
                                actions.add(Map.of("kind", "priority", "value", priority));
                            }
                        }
                    }
                    out.add(new EscRule(name, when, level, priority, tags, actions));
                }
            }
            escalations = out;
        } catch (Exception e) {
            escalations = List.of();
            version = 0;
        }
    }

    /** Sensitive-word hits with first-occurrence de-duplication, like alert:match.aura. */
    public List<Map<String, Object>> matchWords(String text) {
        List<Map<String, Object>> hits = new ArrayList<>();
        if (text == null || text.isEmpty()) return hits;
        for (WordRule r : words) {
            if (r.word != null && !r.word.isEmpty() && text.contains(r.word)) {
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("rule_id", r.id);
                m.put("word", r.word);
                m.put("level", r.level);
                m.put("group", r.group);
                hits.add(m);
            }
        }
        return hits;
    }

    public List<Map<String, Object>> evaluate(String text, int segment, int hits, String speaker) {
        Ctx ctx = new Ctx();
        ctx.text = text == null ? "" : text;
        ctx.segment = segment;
        ctx.hits = hits;
        ctx.urgentHits = 0;
        ctx.textLength = ctx.text.length();
        ctx.speaker = speaker == null ? "" : speaker;
        List<Map<String, Object>> out = new ArrayList<>();
        for (EscRule rule : escalations) {
            List<Map<String, Object>> trace = new ArrayList<>();
            boolean ok = eval(rule.when, ctx, trace);
            if (!ok) continue;
            Map<String, Object> hit = new LinkedHashMap<>();
            hit.put("rule", rule.name);
            hit.put("level", rule.level);
            hit.put("priority", rule.priority);
            hit.put("tags", rule.tags);
            hit.put("actions", rule.actions);
            hit.put("trace", trace);
            out.add(hit);
        }
        return out;
    }

    private Object resolve(JsonNode n, Ctx ctx) {
        if (n == null) return null;
        if (n.isObject() && n.has("var")) {
            String v = n.get("var").asText("");
            switch (v) {
                case "text": return ctx.text;
                case "segment": return ctx.segment;
                case "hits": return ctx.hits;
                case "urgent-hits": return ctx.urgentHits;
                case "text-length": return ctx.textLength;
                case "speaker": return ctx.speaker;
                default: return null;
            }
        }
        if (n.isTextual()) return n.asText();
        if (n.isInt() || n.isLong()) return n.asLong();
        if (n.isNumber()) return n.asDouble();
        if (n.isBoolean()) return n.asBoolean();
        return null;
    }

    private boolean eval(JsonNode expr, Ctx ctx, List<Map<String, Object>> trace) {
        if (expr == null) return false;
        if (!expr.isObject()) return false;
        var fields = expr.fields();
        if (!fields.hasNext()) return false;
        var entry = fields.next();
        String op = entry.getKey();
        JsonNode arg = entry.getValue();
        boolean ok;
        Map<String, Object> t = new LinkedHashMap<>();
        t.put("expr", expr.toString());
        t.put("op", op);
        switch (op) {
            case "and": {
                ok = true;
                if (arg.isArray()) {
                    for (JsonNode a : arg) {
                        if (!eval(a, ctx, trace)) { ok = false; break; }
                    }
                } else ok = false;
                break;
            }
            case "or": {
                ok = false;
                if (arg.isArray()) {
                    for (JsonNode a : arg) {
                        if (eval(a, ctx, trace)) { ok = true; break; }
                    }
                }
                break;
            }
            case "not": {
                ok = !eval(arg.isArray() ? arg.get(0) : arg, ctx, trace);
                break;
            }
            case "=": case "!=": case ">=": case "<=": case ">": case "<": {
                Object a = arg.isArray() && arg.size() > 0 ? resolve(arg.get(0), ctx) : null;
                Object b = arg.isArray() && arg.size() > 1 ? resolve(arg.get(1), ctx) : null;
                ok = cmp(op, a, b);
                t.put("left", a);
                t.put("right", b);
                break;
            }
            case "contains": {
                String hay;
                String needle;
                if (arg.isArray() && arg.size() == 2) {
                    hay = String.valueOf(resolve(arg.get(0), ctx));
                    needle = String.valueOf(resolve(arg.get(1), ctx));
                } else {
                    hay = ctx.text;
                    needle = String.valueOf(resolve(arg.isArray() ? arg.get(0) : arg, ctx));
                }
                ok = hay.contains(needle);
                break;
            }
            case "contains-any": {
                String hay;
                JsonNode needles;
                boolean twoArg = arg.isArray() && arg.size() == 2 && arg.get(1).isArray();
                if (arg.isObject() && arg.has("needles")) {
                    hay = ctx.text;
                    needles = arg.get("needles");
                } else if (twoArg) {
                    hay = String.valueOf(resolve(arg.get(0), ctx));
                    needles = arg.get(1);
                } else {
                    // One-argument form: {"contains-any": ["a", "b"]}.
                    hay = ctx.text;
                    needles = arg;
                }
                ok = false;
                if (needles != null && needles.isArray()) {
                    for (JsonNode n : needles) {
                        Object v = resolve(n, ctx);
                        if (v != null && hay.contains(String.valueOf(v))) { ok = true; break; }
                    }
                }
                break;
            }
            case "in": {
                Object v = arg.isArray() && arg.size() > 0 ? resolve(arg.get(0), ctx) : null;
                JsonNode list = arg.isArray() && arg.size() > 1 ? arg.get(1) : null;
                ok = false;
                if (list != null && list.isArray()) {
                    for (JsonNode n : list) {
                        Object x = resolve(n, ctx);
                        if (v == null ? x == null : v.equals(x)) { ok = true; break; }
                    }
                }
                break;
            }
            default:
                ok = false;
        }
        t.put("ok", ok);
        trace.add(t);
        return ok;
    }

    private static boolean cmp(String op, Object a, Object b) {
        switch (op) {
            case "=": return a == null ? b == null : a.equals(b);
            case "!=": return a == null ? b != null : !a.equals(b);
            default:
                if (!(a instanceof Number) || !(b instanceof Number)) return false;
                double x = ((Number) a).doubleValue();
                double y = ((Number) b).doubleValue();
                switch (op) {
                    case ">=": return x >= y;
                    case "<=": return x <= y;
                    case ">": return x > y;
                    case "<": return x < y;
                    default: return false;
                }
        }
    }
}
