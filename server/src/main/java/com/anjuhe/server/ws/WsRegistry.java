package com.anjuhe.server.ws;

import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

import jakarta.websocket.Session;

/**
 * 连接注册表。只按 userId 分组推送 —— 绝不广播全库事件，
 * 否则 A 家会收到 B 家的告警（《北向接口设计.md》§10）。
 */
@Component
public class WsRegistry {

    private static final Logger log = LoggerFactory.getLogger(WsRegistry.class);

    private final Map<Long, Set<Session>> byUser = new ConcurrentHashMap<>();

    public void add(long userId, Session session) {
        byUser.computeIfAbsent(userId, k -> ConcurrentHashMap.newKeySet()).add(session);
    }

    public void remove(long userId, Session session) {
        Set<Session> set = byUser.get(userId);
        if (set != null) {
            set.remove(session);
            if (set.isEmpty()) {
                byUser.remove(userId);
            }
        }
    }

    public void push(long userId, String json) {
        Set<Session> set = byUser.get(userId);
        if (set == null) {
            return;
        }
        for (Session s : set) {
            try {
                if (s.isOpen()) {
                    s.getBasicRemote().sendText(json);
                }
            } catch (Exception e) {
                log.debug("ws push failed, userId={}", userId);
            }
        }
    }

    public int onlineUsers() {
        return byUser.size();
    }
}
