package com.cybrid.csbench;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.springframework.stereotype.Component;
import org.springframework.web.socket.CloseStatus;
import org.springframework.web.socket.TextMessage;
import org.springframework.web.socket.WebSocketSession;

import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;

@Component
public class WsHub {
    private final ObjectMapper mapper = new ObjectMapper();
    private final Metrics metrics;
    private final ConcurrentHashMap<String, CopyOnWriteArraySet<WebSocketSession>> rooms = new ConcurrentHashMap<>();

    public WsHub(Metrics metrics) {
        this.metrics = metrics;
    }

    private static String key(String tenant, String call) {
        return tenant + "|" + call;
    }

    public void register(String tenant, String call, WebSocketSession session) {
        rooms.computeIfAbsent(key(tenant, call), k -> new CopyOnWriteArraySet<>()).add(session);
        metrics.wsActive.incrementAndGet();
    }

    public void unregister(String tenant, String call, WebSocketSession session) {
        CopyOnWriteArraySet<WebSocketSession> set = rooms.get(key(tenant, call));
        if (set != null && set.remove(session)) {
            metrics.wsActive.decrementAndGet();
            if (set.isEmpty()) rooms.remove(key(tenant, call), set);
        }
    }

    public void sendSnapshot(WebSocketSession session, Map<String, Object> view) {
        try {
            view.put("type", "snapshot");
            session.sendMessage(new TextMessage(mapper.writeValueAsString(view)));
            metrics.wsSnapshotOk.incrementAndGet();
        } catch (Exception e) {
            metrics.wsSnapshotFail.incrementAndGet();
            try { session.close(CloseStatus.SERVER_ERROR); } catch (Exception ignored) {}
        }
    }

    public void push(String tenant, String call, Map<String, Object> view) {
        CopyOnWriteArraySet<WebSocketSession> set = rooms.get(key(tenant, call));
        if (set == null || set.isEmpty() || view == null) return;
        view.put("type", "update");
        String payload;
        try {
            payload = mapper.writeValueAsString(view);
        } catch (Exception e) {
            return;
        }
        for (WebSocketSession s : set) {
            try {
                if (s.isOpen()) {
                    s.sendMessage(new TextMessage(payload));
                    metrics.pushFrames.incrementAndGet();
                }
            } catch (Exception e) {
                set.remove(s);
                metrics.wsActive.decrementAndGet();
                try { s.close(CloseStatus.SERVER_ERROR); } catch (Exception ignored) {}
            }
        }
    }
}
