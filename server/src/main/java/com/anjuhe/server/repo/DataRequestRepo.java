package com.anjuhe.server.repo;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.stereotype.Repository;

/**
 * 数据权利工单（{@code data_request}，§8.2 ~ §8.4）。
 *
 * <p>为什么先落单再干活：导出/删除都是不可逆动作，必须能回答
 * 「谁在什么时候申请了什么范围」。所以工单在<b>受理那一刻</b>就写库，
 * 真正的文件生成/删除放到后台，失败也只改 status，不丢记录。
 */
@Repository
public class DataRequestRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public DataRequestRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record Row(String requestId, String deviceId, Long userId, String type, String format,
                      LocalDate rangeFrom, LocalDate rangeTo, String status, String filePath,
                      String errorMsg, LocalDateTime createdAt, LocalDateTime finishedAt) {
    }

    /**
     * 受理工单：只落一行 PENDING，**不做任何实际的数据导出/删除**。
     *
     * 为什么受理与执行分开：执行可能几十秒甚至失败（数据量大、跨表），
     * 不能让 HTTP 请求等着。先落单，客户端立刻拿到 requestId 去轮询状态。
     */
    public void insert(String requestId, String deviceId, long userId, String type, String format,
                       LocalDate from, LocalDate to) {
        named.update("INSERT INTO data_request "
                        + "(request_id, device_id, user_id, type, format, range_from, range_to, status) "
                        + "VALUES (:id, :did, :uid, :type, :fmt, :from, :to, 'PENDING')",
                new MapSqlParameterSource()
                        .addValue("id", requestId).addValue("did", deviceId).addValue("uid", userId)
                        .addValue("type", type).addValue("fmt", format)
                        .addValue("from", from).addValue("to", to));
    }

    /**
     * 查工单。
     *
     * ⚠️ user_id 是 BIGINT UNSIGNED 且允许为 NULL：直接 (Long) rs.getObject 会
     * ClassCastException（驱动给的是 BigInteger）。必须 getLong + wasNull 两步。
     */
    public Row find(String requestId) {
        List<Row> rows = jdbc.query(
                "SELECT request_id, device_id, user_id, type, format, range_from, range_to, "
                        + "       status, file_path, error_msg, created_at, finished_at "
                        + "FROM data_request WHERE request_id = ?",
                (rs, i) -> {
                    long uid = rs.getLong("user_id");
                    Long userId = rs.wasNull() ? null : uid;
                    return new Row(rs.getString("request_id"), rs.getString("device_id"), userId,
                            rs.getString("type"), rs.getString("format"),
                            rs.getObject("range_from", LocalDate.class),
                            rs.getObject("range_to", LocalDate.class),
                            rs.getString("status"), rs.getString("file_path"), rs.getString("error_msg"),
                            rs.getObject("created_at", LocalDateTime.class),
                            rs.getObject("finished_at", LocalDateTime.class));
                },
                requestId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 执行成功：写文件路径 + 完成时刻。finished_at 用 NOW(3)，不传 Java 时间（时区口径统一） */
    public void markDone(String requestId, String filePath) {
        named.update("UPDATE data_request SET status='DONE', file_path=:p, finished_at=NOW(3) "
                        + "WHERE request_id=:id",
                new MapSqlParameterSource().addValue("id", requestId).addValue("p", filePath));
    }

    /**
     * 执行失败：只改状态和原因，**不删工单**。
     * 截断到 180 字是因为 error_msg 是 VARCHAR(200)，超长在严格模式下会直接抛异常，
     * 那会把「导出失败」变成「失败也没记下来」。
     */
    public void markFailed(String requestId, String error) {
        String msg = error == null ? "未知错误" : (error.length() > 180 ? error.substring(0, 180) : error);
        named.update("UPDATE data_request SET status='FAILED', error_msg=:e, finished_at=NOW(3) "
                        + "WHERE request_id=:id",
                new MapSqlParameterSource().addValue("id", requestId).addValue("e", msg));
    }

    // ---------------- 导出内容（只读，供后台拼 JSON） ----------------

    /** 告警事件（L2）。时间列取 UTC 墙钟，由 Service 传入已换算好的边界 */
    public List<Map<String, Object>> events(String deviceId, LocalDateTime fromUtc, LocalDateTime toUtc) {
        return jdbc.query("SELECT id, alert_type, level, state, source, triggered_at, received_at, "
                        + "       closed_at, device_cleared_at, duration_sec, evidence "
                        + "FROM alert_event WHERE device_id = ? AND triggered_at >= ? AND triggered_at < ? "
                        + "ORDER BY triggered_at",
                (rs, i) -> {
                    Map<String, Object> m = new LinkedHashMap<>();
                    m.put("id", rs.getLong("id"));
                    m.put("type", rs.getString("alert_type"));
                    m.put("level", rs.getInt("level"));
                    m.put("state", rs.getString("state"));
                    m.put("source", rs.getString("source"));
                    m.put("triggeredAt", str(rs.getObject("triggered_at")));
                    m.put("receivedAt", str(rs.getObject("received_at")));
                    m.put("closedAt", str(rs.getObject("closed_at")));
                    m.put("deviceClearedAt", str(rs.getObject("device_cleared_at")));
                    m.put("durationSec", rs.getObject("duration_sec"));
                    m.put("evidence", rs.getString("evidence"));
                    return m;
                }, deviceId, fromUtc, toUtc);
    }

    /** 每日活动统计（L3） */
    public List<Map<String, Object>> dailyStats(String deviceId, LocalDate from, LocalDate to) {
        return jdbc.query("SELECT stat_date, activity_count, first_active, last_active, night_wakeups, mom_change "
                        + "FROM activity_daily WHERE device_id = ? AND stat_date BETWEEN ? AND ? ORDER BY stat_date",
                (rs, i) -> {
                    Map<String, Object> m = new LinkedHashMap<>();
                    m.put("date", str(rs.getObject("stat_date")));
                    m.put("activityCount", rs.getInt("activity_count"));
                    m.put("firstActive", str(rs.getObject("first_active")));
                    m.put("lastActive", str(rs.getObject("last_active")));
                    m.put("nightWakeups", rs.getInt("night_wakeups"));
                    m.put("momChange", rs.getBigDecimal("mom_change"));
                    return m;
                }, deviceId, from, to);
    }

    /** 每日简报（L3） */
    public List<Map<String, Object>> briefings(String deviceId, LocalDate from, LocalDate to) {
        return jdbc.query("SELECT stat_date, source, metrics, text, generated_at FROM daily_briefing "
                        + "WHERE device_id = ? AND stat_date BETWEEN ? AND ? ORDER BY stat_date",
                (rs, i) -> {
                    Map<String, Object> m = new LinkedHashMap<>();
                    m.put("date", str(rs.getObject("stat_date")));
                    m.put("source", rs.getString("source"));
                    m.put("metrics", rs.getString("metrics"));
                    m.put("text", rs.getString("text"));
                    m.put("generatedAt", str(rs.getObject("generated_at")));
                    return m;
                }, deviceId, from, to);
    }

    // ---------------- 删除（L1/L3，绝不动告警） ----------------

    /**
     * 四个 delete* 都只删「传感器流水 / 日聚合 / 简报」这三类。
     *
     * ⚠️ 刻意**不删** alert_event、alert_ack、safety_log、authz_audit：
     * 用户行使删除权，删的是"我家的生活数据"，不是"事故记录"。
     * 事故记录有留存义务，也是出事后唯一能还原经过的证据。
     * 如果哪天有人往这里加 alert_event，等于把这条原则废了。
     */
    public int deleteSensorSamples(String deviceId, LocalDateTime fromUtc, LocalDateTime toUtc) {
        return jdbc.update("DELETE FROM sensor_sample WHERE device_id = ? AND sampled_at >= ? AND sampled_at < ?",
                deviceId, fromUtc, toUtc);
    }

    public int deleteFallSamples(String deviceId, LocalDateTime fromUtc, LocalDateTime toUtc) {
        return jdbc.update("DELETE FROM fall_sample WHERE device_id = ? AND sampled_at >= ? AND sampled_at < ?",
                deviceId, fromUtc, toUtc);
    }

    public int deleteDailyStats(String deviceId, LocalDate from, LocalDate to) {
        return jdbc.update("DELETE FROM activity_daily WHERE device_id = ? AND stat_date BETWEEN ? AND ?",
                deviceId, from, to);
    }

    public int deleteBriefings(String deviceId, LocalDate from, LocalDate to) {
        return jdbc.update("DELETE FROM daily_briefing WHERE device_id = ? AND stat_date BETWEEN ? AND ?",
                deviceId, from, to);
    }

    private static String str(Object o) {
        return o == null ? null : String.valueOf(o);
    }
}
