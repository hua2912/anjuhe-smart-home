package com.anjuhe.server.ws;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Component;

import com.anjuhe.server.common.JwtService;

import jakarta.websocket.CloseReason;
import jakarta.websocket.OnClose;
import jakarta.websocket.OnError;
import jakarta.websocket.OnMessage;
import jakarta.websocket.OnOpen;
import jakarta.websocket.Session;
import jakarta.websocket.server.ServerEndpoint;

/**
 * 连接：ws://host:8080/ws?token=JWT
 * 握手时校验 token，失败按 1008 关闭。心跳仅支持客户端发 "ping" 回 "pong"。
 */
@ServerEndpoint("/ws")
@Component
public class WsEndpoint {

    private static final Logger log = LoggerFactory.getLogger(WsEndpoint.class);

    /** @ServerEndpoint 由容器实例化，拿不到 Spring Bean，只能静态注入 */
    private static JwtService jwtService;
    private static WsRegistry registry;

    private static final String ATTR_USER = "userId";

    @Autowired
    public void setJwtService(JwtService svc) {
        WsEndpoint.jwtService = svc;
    }

    @Autowired
    public void setRegistry(WsRegistry reg) {
        WsEndpoint.registry = reg;
    }

    @OnOpen
    public void onOpen(Session session) {
        String token = queryParam(session, "token");
        Long userId = token == null || jwtService == null ? null : jwtService.parse(token);
        if (userId == null) {
            close(session, "未登录或登录已过期");
            return;
        }
        session.getUserProperties().put(ATTR_USER, userId);
        registry.add(userId, session);
        log.info("ws connected, userId={}, online={}", userId, registry.onlineUsers());
    }

    @OnMessage
    public void onMessage(Session session, String message) {
        if ("ping".equalsIgnoreCase(message == null ? "" : message.trim())) {
            try {
                session.getBasicRemote().sendText("{\"type\":\"pong\"}");
            } catch (Exception ignored) {
                // 连接已断，等 onClose 清理
            }
        }
    }

    @OnClose
    public void onClose(Session session) {
        Object uid = session.getUserProperties().get(ATTR_USER);
        if (uid instanceof Long userId) {
            registry.remove(userId, session);
            log.info("ws closed, userId={}", userId);
        }
    }

    @OnError
    public void onError(Session session, Throwable t) {
        log.debug("ws error: {}", t.getMessage());
    }

    private void close(Session session, String reason) {
        try {
            session.close(new CloseReason(CloseReason.CloseCodes.VIOLATED_POLICY, reason));
        } catch (Exception ignored) {
            // ignore
        }
    }

    private String queryParam(Session session, String name) {
        String query = session.getQueryString();
        if (query == null) {
            return null;
        }
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (eq > 0 && pair.substring(0, eq).equals(name)) {
                return pair.substring(eq + 1);
            }
        }
        return null;
    }
}
