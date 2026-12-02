package com.anjuhe.server.repo;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.stereotype.Repository;

/** 照护内容：每日统计、基线、简报、知情同意 */
@Repository
public class CareRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public CareRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record BriefingRow(LocalDate statDate, String source, String metrics, String text,
                              LocalDateTime generatedAt) {
    }

    public record BaselineRow(String phase, LocalDate warmupStart, int warmupDays,
                              BigDecimal baselineValue, boolean driftFlag, LocalDateTime lastUpdateAt,
                              BigDecimal deltaPct) {
    }

    public record ConsentRow(String subject, String action, String method, Long confirmedBy,
                             LocalDateTime createdAt) {
    }

    public record DailyRow(int activityCount, String firstActive, String lastActive, int nightWakeups,
                           String hourDist) {
    }

    public record AccessRow(String role, String actor, String method, String api, String result,
                            LocalDateTime at) {
    }

    // ---------------- 简报 ----------------

    public BriefingRow briefing(String deviceId, LocalDate date) {
        List<BriefingRow> rows = named.query(
                "SELECT stat_date, source, metrics, text, generated_at FROM daily_briefing "
                        + "WHERE device_id = :did AND stat_date = :d",
                Map.of("did", deviceId, "d", date),
                (rs, i) -> new BriefingRow(rs.getObject("stat_date", LocalDate.class),
                        rs.getString("source"), rs.getString("metrics"), rs.getString("text"),
                        rs.getObject("generated_at", LocalDateTime.class)));
        return rows.isEmpty() ? null : rows.get(0);
    }

    public BriefingRow latestBriefing(String deviceId) {
        List<BriefingRow> rows = jdbc.query(
                "SELECT stat_date, source, metrics, text, generated_at FROM daily_briefing "
                        + "WHERE device_id = ? ORDER BY stat_date DESC LIMIT 1",
                (rs, i) -> new BriefingRow(rs.getObject("stat_date", LocalDate.class),
                        rs.getString("source"), rs.getString("metrics"), rs.getString("text"),
                        rs.getObject("generated_at", LocalDateTime.class)),
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /**
     * 最近 N 天的简报（新的在前）。
     *
     * <p>为什么要有列表接口：App 以前是「今天 / 昨天 / 前天」各打一次单日接口，
     * 历史最多 3 天，且随天数线性增加请求数。一次查回 30 天既省请求，
     * 也让「历史简报」真的是历史，而不是最近三天。
     */
    public List<BriefingRow> recentBriefings(String deviceId, int limit) {
        return jdbc.query(
                "SELECT stat_date, source, metrics, text, generated_at FROM daily_briefing "
                        + "WHERE device_id = ? ORDER BY stat_date DESC LIMIT ?",
                (rs, i) -> new BriefingRow(rs.getObject("stat_date", LocalDate.class),
                        rs.getString("source"), rs.getString("metrics"), rs.getString("text"),
                        rs.getObject("generated_at", LocalDateTime.class)),
                deviceId, limit);
    }

    /**
     * ⚠️ generated_at 用 SQL 的 NOW(3)，不要传 LocalDateTime.now()：
     * 库里是 UTC 墙钟，传 +08:00 会整体偏 8 小时（简报时间显示成"未来"）。
     */
    public void upsertBriefing(String deviceId, LocalDate date, String source, String metricsJson, String text) {
        named.update("INSERT INTO daily_briefing (device_id, stat_date, source, metrics, text, generated_at) "
                        + "VALUES (:did, :d, :src, :m, :t, NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE source=:src, metrics=:m, text=:t, generated_at=NOW(3)",
                new MapSqlParameterSource()
                        .addValue("did", deviceId).addValue("d", date).addValue("src", source)
                        .addValue("m", metricsJson).addValue("t", text));
    }

    public DailyRow daily(String deviceId, LocalDate date) {
        List<DailyRow> rows = named.query(
                "SELECT activity_count, first_active, last_active, night_wakeups, hour_dist "
                        + "FROM activity_daily WHERE device_id = :did AND stat_date = :d",
                Map.of("did", deviceId, "d", date),
                (rs, i) -> new DailyRow(rs.getInt("activity_count"),
                        rs.getString("first_active"), rs.getString("last_active"),
                        rs.getInt("night_wakeups"), rs.getString("hour_dist")));
        return rows.isEmpty() ? null : rows.get(0);
    }

    // ---------------- 基线 ----------------

    public BaselineRow baseline(String deviceId) {
        List<BaselineRow> rows = named.query(
                "SELECT b.phase, b.warmup_start, b.warmup_days, b.baseline_value, b.drift_flag, b.last_update_at, "
                        + "       (SELECT ab.delta_pct FROM activity_baseline ab WHERE ab.device_id = b.device_id "
                        + "         ORDER BY ab.stat_date DESC LIMIT 1) AS delta_pct "
                        + "FROM baseline_state b WHERE b.device_id = :did",
                Map.of("did", deviceId),
                (rs, i) -> new BaselineRow(rs.getString("phase"),
                        rs.getObject("warmup_start", LocalDate.class), rs.getInt("warmup_days"),
                        rs.getBigDecimal("baseline_value"), rs.getBoolean("drift_flag"),
                        rs.getObject("last_update_at", LocalDateTime.class), rs.getBigDecimal("delta_pct")));
        return rows.isEmpty() ? null : rows.get(0);
    }

    // ---------------- 访问审计（FR-11.4） ----------------

    /**
     * 「谁看过我家的数据」——读 {@code authz_audit}。
     * 这张表由 AuthInterceptor 在越权时写 DENY，由 DeviceService 在读取影子/简报时写 ALLOW（带节流）。
     */
    public List<AccessRow> accessLogs(String deviceId, int limit) {
        return jdbc.query(
                "SELECT a.role, u.nickname AS actor, a.method, a.api, a.result, a.ts "
                        + "FROM authz_audit a LEFT JOIN app_user u ON u.id = a.actor_user_id "
                        + "WHERE a.target_device = ? ORDER BY a.ts DESC, a.id DESC LIMIT ?",
                (rs, i) -> new AccessRow(rs.getString("role"), rs.getString("actor"),
                        rs.getString("method"), rs.getString("api"), rs.getString("result"),
                        rs.getObject("ts", LocalDateTime.class)),
                deviceId, limit);
    }

    // ---------------- 同意 ----------------

    public List<ConsentRow> consents(String deviceId) {
        return named.query(
                "SELECT subject, action, method, confirmed_by, created_at FROM consent_record "
                        + "WHERE device_id = :did ORDER BY created_at DESC, id DESC",
                Map.of("did", deviceId),
                (rs, i) -> {
                    // confirmed_by 是 BIGINT UNSIGNED → BigInteger，(Long) 强转会 ClassCastException
                    long cb = rs.getLong("confirmed_by");
                    Long confirmedBy = rs.wasNull() ? null : cb;
                    return new ConsentRow(rs.getString("subject"), rs.getString("action"),
                            rs.getString("method"), confirmedBy,
                            rs.getObject("created_at", LocalDateTime.class));
                });
    }

    public void insertConsent(String deviceId, String subject, Long userId, String action,
                              String method, Long confirmedBy) {
        named.update("INSERT INTO consent_record (device_id, subject, user_id, action, method, confirmed_by) "
                        + "VALUES (:did, :sub, :uid, :act, :m, :by)",
                new MapSqlParameterSource()
                        .addValue("did", deviceId).addValue("sub", subject).addValue("uid", userId)
                        .addValue("act", action).addValue("m", method).addValue("by", confirmedBy));
    }

    /** 每个 subject 的最新一条是否为 GRANT —— 两者都 GRANT 才算「监测已启用」 */
    public boolean monitoringEnabled(String deviceId) {
        Integer granted = named.queryForObject("""
                SELECT COUNT(*) FROM (
                  SELECT c.subject, c.action
                    FROM consent_record c
                    JOIN (SELECT subject, MAX(id) AS mid FROM consent_record
                           WHERE device_id = :did GROUP BY subject) t
                      ON t.mid = c.id
                   WHERE c.action = 'GRANT'
                ) x
                """, Map.of("did", deviceId), Integer.class);
        Integer subjects = named.queryForObject(
                "SELECT COUNT(DISTINCT subject) FROM consent_record WHERE device_id = :did",
                Map.of("did", deviceId), Integer.class);
        return granted != null && subjects != null && subjects > 0 && granted >= subjects;
    }
}
