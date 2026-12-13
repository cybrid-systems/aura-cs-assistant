package com.cybrid.csbench;

import java.util.LinkedHashMap;
import java.util.Map;

/** Environment configuration for the traditional baseline. */
public final class Config {
    private Config() {}

    public static String env(String key, String def) {
        String v = System.getenv(key);
        return v == null || v.isBlank() ? def : v;
    }

    public static int envInt(String key, int def) {
        try {
            return Integer.parseInt(env(key, Integer.toString(def)));
        } catch (NumberFormatException e) {
            return def;
        }
    }

    public static final String PG_HOST = env("PGHOST", "127.0.0.1");
    public static final int PG_PORT = envInt("PGPORT", 5432);
    public static final String PG_USER = env("PGUSER", "cs_app");
    public static final String PG_PASSWORD = env("PGPASSWORD", "bench-app-pass");
    public static final String PG_DATABASE = env("PGDATABASE", "cs");
    public static final String HTTP_HOST = env("CS_HTTP_HOST", "127.0.0.1");
    public static final int HTTP_PORT = envInt("CS_HTTP_PORT", 18080);
    public static final String TOKENS = env("CS_TOKENS", "bench:agent:admin:bench-token");
    public static final String TENANT = env("CS_BENCH_TENANT", "bench");
    public static final String SIDECAR_URL = env("CS_SIDECAR_URL", "http://127.0.0.1:19090");
    public static final String LLM_BASE_URL = env("LLM_BASE_URL", "");
    public static final String LLM_MODEL = env("LLM_MODEL", "mock");
    public static final String LLM_API_KEY = env("LLM_API_KEY", "");
    public static final int LLM_TIMEOUT_MS = envInt("LLM_TIMEOUT_MS", 10000);
    public static final int EMBED_MAX_LEN = envInt("CS_EMBED_MAX_LEN", 64);
    public static final boolean SEED = !"0".equals(env("CS_SEED", "1"));

    public static final class Identity {
        public final String tenant;
        public final String agent;
        public final String role;
        public Identity(String tenant, String agent, String role) {
            this.tenant = tenant;
            this.agent = agent;
            this.role = role;
        }
    }

    /** CS_TOKENS is tenant:agent:role:token,comma-separated, same as the Aura app. */
    public static Map<String, Identity> parseTokens() {
        Map<String, Identity> out = new LinkedHashMap<>();
        for (String row : TOKENS.split(",")) {
            String[] p = row.trim().split(":");
            if (p.length >= 4) {
                out.put(p[3].trim(), new Identity(p[0].trim(), p[1].trim(), p[2].trim()));
            }
        }
        return out;
    }
}
