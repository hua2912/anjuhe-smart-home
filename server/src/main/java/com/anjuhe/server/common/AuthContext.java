package com.anjuhe.server.common;

/** 当前请求的登录用户；由 AuthInterceptor 写入，请求结束时清理 */
public final class AuthContext {

    private static final ThreadLocal<Long> USER = new ThreadLocal<>();

    private AuthContext() {
    }

    public static void set(Long userId) {
        USER.set(userId);
    }

    public static Long userId() {
        Long id = USER.get();
        if (id == null) {
            throw ApiException.unauthorized("UNAUTHORIZED", "请先登录");
        }
        return id;
    }

    public static void clear() {
        USER.remove();
    }
}
