package com.cybrid.csbench;

import org.springframework.stereotype.Component;

import java.util.Map;

@Component
public class Auth {
    private final Map<String, Config.Identity> tokens = Config.parseTokens();

    public Config.Identity identity(String authorization) {
        if (authorization == null || authorization.isBlank()) return null;
        String token = authorization.trim();
        if (token.regionMatches(true, 0, "Bearer ", 0, 7)) {
            token = token.substring(7).trim();
        }
        return tokens.get(token);
    }
}
