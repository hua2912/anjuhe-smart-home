package com.anjuhe.server.common;

/**
 * 业务异常：HTTP 状态码 + 稳定错误码（《北向接口设计.md》0.2）。
 *
 * 两个字段各管一件事，客户端要按 {@code code} 分支，不要按 message 匹配：
 *   - {@code status}：给 HTTP 层看的类别（400/401/403/404/409/429/501），
 *     决定客户端是弹提示、跳登录页，还是重试；
 *   - {@code code}：给业务层看的稳定标识（如 CODE_EXPIRED、NOT_DEVICE_MEMBER），
 *     **一旦发布就不能改**，否则已装机的 App 会走进不认识的分支。
 *
 * 为什么提供 501 而不是统一 404：接口存在但功能没做（如设备下行命令），
 * 501 是诚实的表达；用 404 会让调用方以为是路由写错了，也掩盖了"这里欠着活"。
 */
public class ApiException extends RuntimeException {

    private final int status;
    private final String code;

    public ApiException(int status, String code, String message) {
        super(message);
        this.status = status;
        this.code = code;
    }

    public int getStatus() {
        return status;
    }

    public String getCode() {
        return code;
    }

    public static ApiException badRequest(String code, String msg) {
        return new ApiException(400, code, msg);
    }

    public static ApiException unauthorized(String code, String msg) {
        return new ApiException(401, code, msg);
    }

    public static ApiException forbidden(String code, String msg) {
        return new ApiException(403, code, msg);
    }

    public static ApiException notFound(String code, String msg) {
        return new ApiException(404, code, msg);
    }

    public static ApiException conflict(String code, String msg) {
        return new ApiException(409, code, msg);
    }

    public static ApiException tooMany(String code, String msg) {
        return new ApiException(429, code, msg);
    }

    public static ApiException notImplemented(String code, String msg) {
        return new ApiException(501, code, msg);
    }
}
