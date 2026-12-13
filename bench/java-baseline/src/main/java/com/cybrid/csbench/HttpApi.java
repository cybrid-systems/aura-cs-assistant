package com.cybrid.csbench;

import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

@RestController
public class HttpApi {
    private static final Pattern ID = Pattern.compile("^[A-Za-z0-9._:-]{1,64}$");
    private final Repo repo;
    private final Db db;
    private final Metrics metrics;
    private final WsHub hub;
    private final Auth auth;
    private final RuleModule ruleModule;

    public HttpApi(Repo repo, Db db, Metrics metrics, WsHub hub, Auth auth, RuleModule ruleModule) {
        this.repo = repo;
        this.db = db;
        this.metrics = metrics;
        this.hub = hub;
        this.auth = auth;
        this.ruleModule = ruleModule;
    }

    private Config.Identity identity(String authorization) {
        return auth.identity(authorization);
    }

    private static String jstr(Map<String, Object> m, String k) {
        Object v = m.get(k);
        return v instanceof String ? (String) v : null;
    }

    private static Long jnum(Map<String, Object> m, String k) {
        Object v = m.get(k);
        return v instanceof Number ? ((Number) v).longValue() : null;
    }

    private static boolean jbool(Map<String, Object> m, String k, boolean def) {
        Object v = m.get(k);
        return v instanceof Boolean ? (Boolean) v : def;
    }

    @GetMapping({"/health", "/api/v1/health", "/api/v1/healthz"})
    public ResponseEntity<Map<String, Object>> health() {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("ok", true);
        return ResponseEntity.ok(body);
    }

    @GetMapping("/api/v1/readyz")
    public ResponseEntity<Map<String, Object>> readyz() {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("ok", db.ready());
        return db.ready() ? ResponseEntity.ok(body) : ResponseEntity.status(503).body(body);
    }

    @GetMapping(value = "/api/v1/metrics", produces = MediaType.TEXT_PLAIN_VALUE)
    public String metrics() {
        return metrics.prometheus();
    }

    @PostMapping("/api/v1/sessions")
    public ResponseEntity<?> start(@RequestHeader(value = "Authorization", required = false) String authorization,
                                   @RequestBody Map<String, Object> body) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        if (!"agent".equals(id.role) && !"admin".equals(id.role)) return forbidden();
        String call = jstr(body, "call_id");
        String agent = jstr(body, "agent_id");
        Long started = jnum(body, "started_at_ms");
        if (call == null || !ID.matcher(call).matches() || agent == null || !ID.matcher(agent).matches()
                || started == null || started < 0) {
            return bad("缺少 call_id、agent_id 或 started_at_ms");
        }
        Map<String, Object> row = repo.startSession(id.tenant, call, agent, started);
        return row == null ? ResponseEntity.status(404).body(Map.of("error", "没有这通通话"))
                : ResponseEntity.ok(row);
    }

    @GetMapping("/api/v1/sessions/{call_id}")
    public ResponseEntity<?> snapshot(@RequestHeader(value = "Authorization", required = false) String authorization,
                                      @PathVariable("call_id") String call) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        Map<String, Object> view = repo.snapshot(id.tenant, call);
        return view == null ? ResponseEntity.status(404).body(Map.of("error", "没有这通通话"))
                : ResponseEntity.ok(view);
    }

    @GetMapping("/api/v1/sessions/{call_id}/suggestions")
    public ResponseEntity<?> suggestions(@RequestHeader(value = "Authorization", required = false) String authorization,
                                         @PathVariable("call_id") String call) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        return ResponseEntity.ok(Map.of("suggestions", repo.suggestions(id.tenant, call)));
    }

    @PostMapping("/api/v1/sessions/{call_id}/segments")
    public ResponseEntity<?> segment(@RequestHeader(value = "Authorization", required = false) String authorization,
                                     @PathVariable("call_id") String call,
                                     @RequestBody Map<String, Object> body) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        if (!"agent".equals(id.role) && !"admin".equals(id.role)) return forbidden();
        Long seg = jnum(body, "segment_index");
        String speaker = jstr(body, "speaker");
        String text = jstr(body, "text");
        Long start = jnum(body, "start_ms");
        Long end = jnum(body, "end_ms");
        boolean isFinal = jbool(body, "is_final", true);
        if (seg == null || seg < 0 || seg > 1_000_000 ||
                (!"customer".equals(speaker) && !"agent".equals(speaker)) ||
                text == null || start == null || end == null || start < 0 || end < 0) {
            return bad("转写字段不完整");
        }
        Repo.SegmentResult r = repo.segment(id.tenant, call, seg.intValue(), speaker, text, start, end, isFinal);
        if (r == null) return ResponseEntity.status(404).body(Map.of("error", "没有这通通话"));
        if (r.duplicate) return ResponseEntity.ok(Map.of("status", "duplicate", "alerts", List.of()));
        Map<String, Object> resp = new LinkedHashMap<>();
        resp.put("status", "stored");
        resp.put("alerts", r.alerts);
        resp.put("escalations", r.escalations);
        resp.put("escalation_ms", 0);
        Map<String, Object> view = repo.snapshot(id.tenant, call);
        if (view != null) hub.push(id.tenant, call, view);
        return ResponseEntity.ok(resp);
    }

    @PostMapping("/api/v1/sessions/{call_id}/end")
    public ResponseEntity<?> end(@RequestHeader(value = "Authorization", required = false) String authorization,
                                 @PathVariable("call_id") String call,
                                 @RequestBody Map<String, Object> body) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        Long ended = jnum(body, "ended_at_ms");
        if (ended == null || ended < 0) return bad("缺少 ended_at_ms");
        Map<String, Object> row = repo.endSession(id.tenant, call, ended);
        return row == null ? ResponseEntity.status(404).body(Map.of("error", "没有这通通话"))
                : ResponseEntity.ok(row);
    }

    @PostMapping("/api/v1/kb/search")
    public ResponseEntity<?> search(@RequestHeader(value = "Authorization", required = false) String authorization,
                                    @RequestBody Map<String, Object> body) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        String query = jstr(body, "query");
        if (query == null || query.isBlank() || query.length() > 2000) return bad("缺少 query");
        Long rawK = jnum(body, "top_k");
        if (rawK == null) rawK = jnum(body, "limit");
        int k = rawK == null ? 5 : (int) Math.max(1, Math.min(20, rawK));
        List<Map<String, Object>> hits = new java.util.ArrayList<>();
        for (TextFeatures.Hit h : repo.search(id.tenant, query, k)) hits.add(h.toMap());
        return ResponseEntity.ok(Map.of("hits", hits));
    }

    @GetMapping("/api/v1/rules")
    public ResponseEntity<?> rules(@RequestHeader(value = "Authorization", required = false) String authorization) {
        Config.Identity id = identity(authorization);
        if (id == null) return unauthorized();
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("version", ruleModule.version());
        out.put("sensitive", ruleModule.words().size());
        return ResponseEntity.ok(out);
    }

    @GetMapping("/api/v1/pipeline/stats")
    public ResponseEntity<?> pipelineStats() {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("rss_kb", rssKb());
        out.put("threads", threads());
        out.put("ws_active", metrics.wsActive.get());
        return ResponseEntity.ok(out);
    }

    private static long rssKb() {
        try {
            String statm = Files.readString(Path.of("/proc/self/statm")).trim();
            String[] xs = statm.split(" ");
            return xs.length > 1 ? Long.parseLong(xs[1]) * 4 : 0;
        } catch (Exception e) {
            return 0;
        }
    }

    private static int threads() {
        try {
            for (String line : Files.readAllLines(Path.of("/proc/self/status"))) {
                if (line.startsWith("Threads:")) {
                    return Integer.parseInt(line.substring(8).trim());
                }
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    private static ResponseEntity<?> unauthorized() {
        return ResponseEntity.status(401).body(Map.of("error", "unauthorized"));
    }

    private static ResponseEntity<?> forbidden() {
        return ResponseEntity.status(403).body(Map.of("error", "forbidden"));
    }

    private static ResponseEntity<?> bad(String message) {
        return ResponseEntity.badRequest().body(Map.of("error", message));
    }

    @ExceptionHandler(Exception.class)
    public ResponseEntity<?> error(Exception e) {
        e.printStackTrace();
        return ResponseEntity.internalServerError().body(Map.of("error",
                e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage()));
    }
}
