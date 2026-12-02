package com.anjuhe.server.common;

/** 统一错误体：code 供前端判断，message 直接展示给用户 */
public record ErrorResponse(String code, String message, String traceId) {
}
