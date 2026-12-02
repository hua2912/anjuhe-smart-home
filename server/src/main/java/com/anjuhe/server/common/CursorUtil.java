package com.anjuhe.server.common;

import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.Base64;

/**
 * 告警列表游标：base64url("epochMilli|id")，客户端原样回传、不解析。
 *
 * 为什么不用 offset：补报的旧告警按 received_at 插到列表靠前位置，
 * offset 翻页必然重复或漏条（《实现计划-北向.md》4.4.2）。
 */
public final class CursorUtil {

    private CursorUtil() {
    }

    /**
     * 用「上一行的时间 + 主键」编码游标。
     *
     * 必须带 id：同一毫秒可能有多条告警（补报时尤其常见），
     * 只按时间翻页会把同一毫秒的几条重复或漏掉。
     */
    public static String encode(LocalDateTime receivedAt, long id) {
        long millis = receivedAt.toInstant(ZoneOffset.UTC).toEpochMilli();
        return Base64.getUrlEncoder().withoutPadding()
                .encodeToString((millis + "|" + id).getBytes(StandardCharsets.UTF_8));
    }

    /** 返回 [epochMilli, id]；非法游标抛 400 */
    public static long[] decode(String cursor) {
        try {
            String raw = new String(Base64.getUrlDecoder().decode(cursor), StandardCharsets.UTF_8);
            String[] parts = raw.split("\\|");
            if (parts.length != 2) {
                throw new IllegalArgumentException("shape");
            }
            return new long[] {Long.parseLong(parts[0]), Long.parseLong(parts[1])};
        } catch (Exception e) {
            throw ApiException.badRequest("INVALID_PARAM", "游标格式不正确");
        }
    }

    /**
     * 毫秒时间戳 → UTC LocalDateTime。
     *
     * 必须按 UTC 还原：库里存的就是 UTC 墙钟，若按系统时区还原，
     * 游标一进一出就会整体偏 8 小时，第二页直接查不到数据。
     */
    public static LocalDateTime millisToUtc(long millis) {
        return LocalDateTime.ofInstant(Instant.ofEpochMilli(millis), ZoneOffset.UTC);
    }
}
