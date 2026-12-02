package com.anjuhe.server.repo;

import java.time.LocalDateTime;
import java.time.temporal.ChronoUnit;
import java.util.List;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

import com.anjuhe.server.common.TimeUtil;

/**
 * 上下线区间（{@code connectivity_event}）。
 *
 * <p>这张表是「离线了多久」的唯一事实来源：简报的 {@code offline_minutes} 由它推算，
 * 不能靠影子时间差去猜（一次断电 + 补报会算错）。约定：
 * <ul>
 *   <li>一行 = 一段<b>在线</b>区间，{@code duration_sec} 是这段在线持续了多久。</li>
 * <ul>
 *   <li>设备在线 = 有一行 {@code offline_at IS NULL}；</li>
 *   <li>下线时把那一行补上 {@code offline_at} 与 {@code duration_sec}，<b>不新插一行</b>；</li>
 *   <li>同一设备任何时刻最多一条未闭合行（由 {@link #hasOpen} 保证）。</li>
 * </ul>
 */
@Repository
public class ConnectivityRepo {

    private final JdbcTemplate jdbc;

    public ConnectivityRepo(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public record OpenRow(long id, String deviceId, LocalDateTime onlineAt) {
    }

    public boolean hasOpen(String deviceId) {
        Integer n = jdbc.queryForObject(
                "SELECT COUNT(*) FROM connectivity_event WHERE device_id = ? AND offline_at IS NULL",
                Integer.class, deviceId);
        return n != null && n > 0;
    }

    /** 设备开始在线；重复调用不会产生第二条 open 行 */
    public void open(String deviceId, LocalDateTime onlineAt) {
        if (hasOpen(deviceId)) {
            return;
        }
        jdbc.update("INSERT INTO connectivity_event (device_id, online_at) VALUES (?, ?)",
                deviceId, onlineAt);
    }

    /**
     * 关闭当前在线区间。
     *
     * <p>时长交给 SQL 算（{@code TIMESTAMPDIFF}）：Java 侧算要处理库里存的是 UTC 墙钟，
     * 稍不注意就偏 8 小时。
     *
     * @return 被关闭的区间条数；0 表示本来就没有 open 行
     */
    public int closeOpen(String deviceId, LocalDateTime offlineAt) {
        return jdbc.update(
                "UPDATE connectivity_event "
                        + "SET offline_at = ?, duration_sec = TIMESTAMPDIFF(SECOND, online_at, ?) "
                        + "WHERE device_id = ? AND offline_at IS NULL",
                offlineAt, offlineAt, deviceId);
    }

    /**
     * 某窗口内的累计<b>离线</b>秒数（简报的 offline_minutes 用它）。
     *
     * <p>⚠️ 不能直接 {@code SUM(duration_sec)} —— 那一行存的是<b>在线</b>时长
     * （{@code online_at → offline_at}），离线是区间与区间之间的<b>空档</b>，
     * 表里根本没有对应的行。必须把区间按时间排好，逐段算空隙：
     * <pre>
     *   [窗口开始]        (空档 = 离线)        [online_at ─── offline_at]   (空档)   [窗口结束]
     * </pre>
     *
     * <p>两个边界要小心：
     * <ul>
     *   <li><b>窗口前没有区间记录</b>（这台设备今天第一次上报是在 08:00）：
     *       00:00~08:00 是「不知道」不是「离线」，不能算进去，否则简报会写「离线 8 小时」；</li>
     *   <li><b>最后一段已闭合且之后没有新的在线</b>：空档一直延续到窗口结束，这段要算。</li>
     * </ul>
     */
    public long offlineSecondsSince(String deviceId, LocalDateTime from) {
        return offlineSeconds(deviceId, from, TimeUtil.nowUtc());
    }

    public long offlineSeconds(String deviceId, LocalDateTime from, LocalDateTime to) {
        if (from == null || to == null || !to.isAfter(from)) {
            return 0L;
        }
        // 取所有与窗口有交集的区间：仍在线的（offline_at IS NULL）也算，它覆盖到窗口结束
        List<Span> spans = jdbc.query(
                "SELECT online_at, offline_at FROM connectivity_event "
                        + "WHERE device_id = ? AND (offline_at IS NULL OR offline_at >= ?) "
                        + "ORDER BY online_at",
                (rs, i) -> new Span(rs.getObject("online_at", LocalDateTime.class),
                        rs.getObject("offline_at", LocalDateTime.class)),
                deviceId, from);
        if (spans.isEmpty()) {
            return 0L;   // 一条区间都没有 = 无从判断，按 0 处理（简报不会凭空说离线）
        }
        // 窗口开始前有没有在线记录：没有就说明「第一次上报之前的状态是未知的」
        Integer before = jdbc.queryForObject(
                "SELECT COUNT(*) FROM connectivity_event WHERE device_id = ? AND online_at < ?",
                Integer.class, deviceId, from);

        LocalDateTime cursor = (before != null && before > 0) ? from : max(from, spans.get(0).onlineAt());
        long offline = 0;
        for (Span s : spans) {
            LocalDateTime start = max(from, s.onlineAt());
            LocalDateTime end = min(to, s.offlineAt() == null ? to : s.offlineAt());
            if (start.isAfter(cursor)) {
                offline += ChronoUnit.SECONDS.between(cursor, start);   // 上一段结束到这一段开始 = 离线
            }
            if (end.isAfter(cursor)) {
                cursor = end;
            }
        }
        if (to.isAfter(cursor)) {
            offline += ChronoUnit.SECONDS.between(cursor, to);   // 最后一次下线后再没上来过
        }
        return Math.max(offline, 0L);
    }

    private record Span(LocalDateTime onlineAt, LocalDateTime offlineAt) {
    }

    private static LocalDateTime max(LocalDateTime a, LocalDateTime b) {
        return a.isAfter(b) ? a : b;
    }

    private static LocalDateTime min(LocalDateTime a, LocalDateTime b) {
        return a.isBefore(b) ? a : b;
    }

    public List<OpenRow> listOpen() {
        return jdbc.query(
                "SELECT id, device_id, online_at FROM connectivity_event WHERE offline_at IS NULL",
                (rs, i) -> new OpenRow(rs.getLong("id"), rs.getString("device_id"),
                        rs.getObject("online_at", LocalDateTime.class)));
    }
}
