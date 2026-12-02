package com.anjuhe.server.repo;

import java.sql.Time;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Map;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

import com.anjuhe.server.common.TimeUtil;

/**
 * 每日活动统计 {@code activity_daily} 的唯一写入点。
 *
 * <p>为什么需要它：{@code GET /devices/{id}/stats/daily} 和「AI 简报」都读这张表，
 * 但在 2026-11-02 之前**没有任何代码写它** —— 于是 App 的「活动规律」「今日简报」
 * 永远是空的，只能靠客户端写死数据撑场面。这里把固件真正上报的
 * {@code presence} 翻转换成活动次数，App 才有真实数据可显示。
 *
 * <p>口径（与《需求文档》§8.14 / FR-6 一致）：
 * <ul>
 *   <li>一次活动 = 人体红外由「无人」变「有人」。不用采样数，否则 10 秒一报会把数字放大 6 倍；</li>
 *   <li>日期按 Asia/Shanghai 切分（{@link TimeUtil#todayCn()}），不是 UTC —— 否则凌晨的活动会算到前一天；</li>
 *   <li>夜间起身 = 22:00~06:00 之间的活动；</li>
 *   <li>{@code hour_dist} 是 24 维数组，用 JSON 存，读改写即可（单消费者线程，无并发写）。</li>
 * </ul>
 */
@Repository
public class ActivityRepo {

    private static final int HOURS = 24;

    private final JdbcTemplate jdbc;

    public ActivityRepo(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    /** 记一次活动。由 {@code IotDaIngestService} 在 presence 由 OFF 变 ON 时调用。 */
    public void recordActivity(String deviceId) {
        OffsetDateTime now = TimeUtil.nowCn();
        LocalDate date = now.toLocalDate();
        int hour = now.getHour();
        LocalTime at = now.toLocalTime().withNano(0);
        int night = (hour >= 22 || hour < 6) ? 1 : 0;

        List<Map<String, Object>> rows = jdbc.queryForList(
                "SELECT activity_count, hour_dist, first_active, last_active, night_wakeups "
                        + "FROM activity_daily WHERE device_id = ? AND stat_date = ?",
                deviceId, date);

        if (rows.isEmpty()) {
            int[] dist = new int[HOURS];
            dist[hour] = 1;
            jdbc.update("INSERT INTO activity_daily "
                            + "(device_id, stat_date, activity_count, hour_dist, first_active, last_active, night_wakeups) "
                            + "VALUES (?,?,?,?,?,?,?)",
                    deviceId, date, 1, toJson(dist), Time.valueOf(at), Time.valueOf(at), night);
            return;
        }

        Map<String, Object> row = rows.get(0);
        int[] dist = parse(row.get("hour_dist"));
        dist[hour] = dist[hour] + 1;

        int count = ((Number) row.get("activity_count")).intValue() + 1;
        LocalTime first = toLocalTime(row.get("first_active"));
        if (first == null || at.isBefore(first)) {
            first = at;
        }
        int nightWakeups = ((Number) row.get("night_wakeups")).intValue() + night;

        jdbc.update("UPDATE activity_daily SET activity_count = ?, hour_dist = ?, "
                        + "first_active = ?, last_active = ?, night_wakeups = ? "
                        + "WHERE device_id = ? AND stat_date = ?",
                count, toJson(dist), Time.valueOf(first), Time.valueOf(at), nightWakeups,
                deviceId, date);
    }

    // ---------------- 内部 ----------------

    private static LocalTime toLocalTime(Object v) {
        if (v instanceof Time t) {
            return t.toLocalTime();
        }
        if (v instanceof java.time.LocalTime lt) {
            return lt;
        }
        return null;
    }

    private static int[] parse(Object raw) {
        int[] dist = new int[HOURS];
        if (raw == null) {
            return dist;
        }
        String s = raw.toString().trim();
        if (!s.startsWith("[") || !s.endsWith("]")) {
            return dist;
        }
        String body = s.substring(1, s.length() - 1).trim();
        if (body.isEmpty()) {
            return dist;
        }
        String[] parts = body.split(",");
        for (int i = 0; i < HOURS && i < parts.length; i++) {
            try {
                dist[i] = Integer.parseInt(parts[i].trim());
            } catch (NumberFormatException ignored) {
                dist[i] = 0;
            }
        }
        return dist;
    }

    private static String toJson(int[] dist) {
        StringBuilder sb = new StringBuilder("[");
        for (int i = 0; i < dist.length; i++) {
            if (i > 0) {
                sb.append(',');
            }
            sb.append(dist[i]);
        }
        return sb.append(']').toString();
    }
}
