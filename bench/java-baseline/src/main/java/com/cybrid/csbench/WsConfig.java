package com.cybrid.csbench;

import org.springframework.context.annotation.Configuration;
import org.springframework.web.socket.CloseStatus;
import org.springframework.web.socket.TextMessage;
import org.springframework.web.socket.WebSocketSession;
import org.springframework.web.socket.config.annotation.EnableWebSocket;
import org.springframework.web.socket.config.annotation.WebSocketConfigurer;
import org.springframework.web.socket.config.annotation.WebSocketHandlerRegistry;
import org.springframework.web.socket.handler.TextWebSocketHandler;

import java.net.URI;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;

@Configuration
@EnableWebSocket
public class WsConfig implements WebSocketConfigurer {
    private final Repo repo;
    private final WsHub hub;
    private final Auth auth;

    public WsConfig(Repo repo, WsHub hub, Auth auth) {
        this.repo = repo;
        this.hub = hub;
        this.auth = auth;
    }

    @Override
    public void registerWebSocketHandlers(WebSocketHandlerRegistry registry) {
        registry.addHandler(new Handler(), "/live", "/api/v1/live").setAllowedOrigins("*");
    }

    private static Map<String, String> query(String raw) {
        Map<String, String> out = new LinkedHashMap<>();
        if (raw == null || raw.isBlank()) return out;
        for (String pair : raw.split("&")) {
            int i = pair.indexOf('=');
            if (i < 0) continue;
            out.put(URLDecoder.decode(pair.substring(0, i), StandardCharsets.UTF_8),
                    URLDecoder.decode(pair.substring(i + 1), StandardCharsets.UTF_8));
        }
        return out;
    }

    private final class Handler extends TextWebSocketHandler {
        @Override
        public void afterConnectionEstablished(WebSocketSession session) throws Exception {
            URI uri = session.getUri();
            if (uri == null) {
                session.close(CloseStatus.BAD_DATA);
                return;
            }
            Map<String, String> q = query(uri.getRawQuery());
            String authHeader = session.getHandshakeHeaders().getFirst("Authorization");
            Config.Identity id = auth.identity(authHeader);
            if (id == null && q.containsKey("token")) id = auth.identity(q.get("token"));
            String call = q.get("call_id");
            if (id == null || call == null || call.isBlank()) {
                session.close(CloseStatus.POLICY_VIOLATION);
                return;
            }
            session.getAttributes().put("tenant", id.tenant);
            session.getAttributes().put("call", call);
            hub.register(id.tenant, call, session);
            Map<String, Object> view = repo.snapshot(id.tenant, call);
            if (view == null) {
                hub.unregister(id.tenant, call, session);
                session.close(CloseStatus.POLICY_VIOLATION);
                return;
            }
            hub.sendSnapshot(session, view);
        }

        @Override
        protected void handleTextMessage(WebSocketSession session, TextMessage message) {
            // Clients only receive frames in this baseline.
        }

        @Override
        public void afterConnectionClosed(WebSocketSession session, CloseStatus status) {
            Object t = session.getAttributes().get("tenant");
            Object c = session.getAttributes().get("call");
            if (t != null && c != null) hub.unregister(String.valueOf(t), String.valueOf(c), session);
        }
    }
}
