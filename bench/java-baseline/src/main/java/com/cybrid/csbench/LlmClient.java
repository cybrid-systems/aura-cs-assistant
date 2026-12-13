package com.cybrid.csbench;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.springframework.stereotype.Component;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** OpenAI-compatible chat client; degrades to a local template like the Aura app. */
@Component
public class LlmClient {
    private final ObjectMapper mapper = new ObjectMapper();
    private final HttpClient http = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(2))
            .version(HttpClient.Version.HTTP_1_1)
            .build();

    public static final class Result {
        public final String text;
        public final String source;
        public final String model;
        public final boolean ok;
        public Result(String text, String source, String model, boolean ok) {
            this.text = text;
            this.source = source;
            this.model = model;
            this.ok = ok;
        }
    }

    public boolean available() {
        return !Config.LLM_BASE_URL.isBlank();
    }

    public Result suggest(String context, String knowledge, String customerText) {
        if (!available()) {
            return fallback(knowledge);
        }
        try {
            String system = "你是中文客服实时话术助手。只输出一条给坐席的、礼貌、具体、可立即照做的建议,不超过80字。不要输出JSON。";
            String user = "通话上下文:\n" + context + "\n知识库:\n" + knowledge +
                    "\n客户刚说:\n" + customerText + "\n给坐席的下一步建议:";
            Map<String, Object> msg1 = new LinkedHashMap<>();
            msg1.put("role", "system");
            msg1.put("content", system);
            Map<String, Object> msg2 = new LinkedHashMap<>();
            msg2.put("role", "user");
            msg2.put("content", user);
            List<Map<String, Object>> messages = new ArrayList<>();
            messages.add(msg1);
            messages.add(msg2);
            Map<String, Object> body = new LinkedHashMap<>();
            body.put("model", Config.LLM_MODEL);
            body.put("messages", messages);
            body.put("max_tokens", 220);
            body.put("temperature", 0.2);
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(trimSlash(Config.LLM_BASE_URL) + "/chat/completions"))
                    .timeout(Duration.ofMillis(Config.LLM_TIMEOUT_MS))
                    .header("Content-Type", "application/json")
                    .POST(HttpRequest.BodyPublishers.ofString(mapper.writeValueAsString(body)));
            if (!Config.LLM_API_KEY.isBlank()) {
                b.header("Authorization", "Bearer " + Config.LLM_API_KEY);
            }
            HttpResponse<String> res = http.send(b.build(), HttpResponse.BodyHandlers.ofString());
            if (res.statusCode() < 200 || res.statusCode() >= 300) {
                return fallback(knowledge);
            }
            JsonNode root = mapper.readTree(res.body());
            JsonNode choices = root.get("choices");
            if (choices == null || !choices.isArray() || choices.isEmpty()) {
                return fallback(knowledge);
            }
            JsonNode content = choices.get(0).path("message").path("content");
            if (content.isMissingNode() || content.asText().isBlank()) {
                return fallback(knowledge);
            }
            return new Result(content.asText(), "llm", Config.LLM_MODEL, true);
        } catch (Exception e) {
            return fallback(knowledge);
        }
    }

    private Result fallback(String knowledge) {
        String snippet = "";
        if (knowledge != null) {
            for (String line : knowledge.split("\n")) {
                if (line.startsWith("- ")) {
                    int idx = line.indexOf(": ");
                    snippet = idx >= 0 ? line.substring(idx + 2) : line.substring(2);
                    break;
                }
            }
        }
        String text = snippet.isBlank()
                ? "先确认订单/账号状态和客户诉求,再给出退款、发货或报修的可执行下一步。"
                : "先确认客户诉求,再参考:「" + snippet.substring(0, Math.min(80, snippet.length())) + "」给出可执行下一步。";
        return new Result(text, "fallback", "", false);
    }

    private static String trimSlash(String s) {
        return s.endsWith("/") ? s.substring(0, s.length() - 1) : s;
    }
}
