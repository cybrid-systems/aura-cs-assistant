package com.cybrid.csbench;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.springframework.stereotype.Component;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.Map;

/** Calls the independent FastAPI/ONNX sidecar. */
@Component
public class EmbedClient {
    private final ObjectMapper mapper = new ObjectMapper();
    private final HttpClient http = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(2))
            .version(HttpClient.Version.HTTP_1_1)
            .build();

    public boolean ready() {
        try {
            HttpRequest req = HttpRequest.newBuilder(URI.create(Config.SIDECAR_URL + "/health"))
                    .timeout(Duration.ofSeconds(2)).GET().build();
            HttpResponse<String> res = http.send(req, HttpResponse.BodyHandlers.ofString());
            return res.statusCode() == 200 && res.body().contains("\"ok\":true");
        } catch (Exception e) {
            return false;
        }
    }

    public float[] embed(String text) {
        try {
            Map<String, Object> body = new LinkedHashMap<>();
            body.put("text", text == null ? "" : text);
            HttpRequest req = HttpRequest.newBuilder(URI.create(Config.SIDECAR_URL + "/embed"))
                    .timeout(Duration.ofSeconds(20))
                    .header("Content-Type", "application/json")
                    .POST(HttpRequest.BodyPublishers.ofString(mapper.writeValueAsString(body)))
                    .build();
            HttpResponse<String> res = http.send(req, HttpResponse.BodyHandlers.ofString());
            if (res.statusCode() != 200) {
                throw new IllegalStateException("sidecar embed status " + res.statusCode());
            }
            JsonNode root = mapper.readTree(res.body());
            JsonNode arr = root.get("embedding");
            if (arr == null || !arr.isArray()) {
                throw new IllegalStateException("sidecar embed missing embedding");
            }
            float[] out = new float[arr.size()];
            for (int i = 0; i < out.length; i++) {
                out[i] = (float) arr.get(i).asDouble();
            }
            return out;
        } catch (Exception e) {
            throw new IllegalStateException("sidecar embed failed: " + e.getMessage(), e);
        }
    }
}
