package com.anjuhe.server.common;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.OffsetDateTime;
import java.time.ZoneId;
import java.time.ZoneOffset;

/**
 * 库里时间按 UTC 存（DATETIME(3)，JDBC connectionTimeZone=UTC），
 * 对外一律输出 +08:00 —— 《实现计划-北向.md》五、5.1 约定。
 */
public final class TimeUtil {

    public static final ZoneId CN = ZoneId.of("Asia/Shanghai");

    private TimeUtil() {
    }

    /** UTC 墙钟 -> 北京时间带偏移 */
    public static OffsetDateTime toCn(LocalDateTime utc) {
        return utc == null ? null : utc.atOffset(ZoneOffset.UTC).atZoneSameInstant(CN).toOffsetDateTime();
    }

    /** 当前本地日期（统计按 Asia/Shanghai 切日，不是 UTC 日期） */
    public static LocalDate todayCn() {
        return LocalDate.now(CN);
    }

    /**
     * 当前 UTC 墙钟。
     * ⚠️ 写库、和库里的 created_at 比较，一律用这个，**不能用 LocalDateTime.now()**：
     * 连接串里 connectionTimeZone=UTC，LocalDateTime.now() 是 +08:00 的墙钟，
     * 直接写进去会整体偏 8 小时（表现为「最后活动时间比实际早 8 小时」）。
     */
    public static LocalDateTime nowUtc() {
        return LocalDateTime.now(ZoneOffset.UTC);
    }

    /** 对外展示用的"现在"（带 +08:00 偏移），不要套 toCn() */
    public static OffsetDateTime nowCn() {
        return OffsetDateTime.now(CN);
    }
}
