package com.anjuhe.server.repo;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.support.GeneratedKeyHolder;
import org.springframework.jdbc.support.KeyHolder;
import org.springframework.stereotype.Repository;

/** 告警事件、处置记录、安全日志、活动统计 */
@Repository
public class AlertRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public AlertRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record AlertRow(long id, String deviceId, String type, int level, String state, String source,
                           String evidence, String cause, LocalDateTime triggeredAt, LocalDateTime receivedAt,
                           boolean deliveredLate, Integer durationSec,
                           LocalDateTime ackedAt, LocalDateTime closedAt, String clearResult,
                           LocalDateTime deviceClearedAt) {
    }

    public record AckRow(String action, String role, String by, LocalDateTime at) {
    }

    public record LogRow(long id, Long eventId, String type, String summary, LocalDateTime closedAt) {
    }

    public record StatRow(java.time.LocalDate statDate, int activityCount, String hourDist,
                          String firstActive, String lastActive, int nightWakeups, java.math.BigDecimal momChange) {
    }

    // ---------------- 写 ----------------

    /**
     * 给「服务端自己判出来的告警」分配一个 seq（设备告警的 seq 由固件给）。
     *
     * MAX+1 而不是用自增主键：seq 的业务含义是"这台设备的第几条事件"，
     * 服务端派的号必须和固件的号在同一序列里，否则 UNIQUE(device_id, seq) 会撞。
     * 并发下可能拿到同一个号 —— 由唯一键兜底（后到的那条冲突失败，当作重复丢弃），
     * 不会写重，代价是极小概率丢一条服务端告警，这个取舍可接受。
     */
    public int nextSeq(String deviceId) {
        Integer max = jdbc.queryForObject(
                "SELECT IFNULL(MAX(seq),0) FROM alert_event WHERE device_id = ?", Integer.class, deviceId);
        return (max == null ? 0 : max) + 1;
    }

    /**
     * 告警入库的唯一入口，返回自增 id（后续 ACK / CLEAR / 推送全用它）。
     *
     * <p>{@code received_at} 交给 SQL 的 {@code NOW(3)}，不用应用时间：应用与数据库时钟
     * 可能不同步，而 {@code triggered_at} 来自设备（补报时可能是几分钟前）。
     * 两者相减正是生成列 {@code delivered_late} 的判据，所以这两个时间必须来自各自真实的时钟。
     *
     * <p>{@code seq} 由设备单调递增，{@code UNIQUE(device_id, seq)} 让重复补报<b>直接冲突失败</b>。
     * 调用方必须捕获 {@code DuplicateKeyException} 并当作"已入库"处理，<b>不能重试插入</b>，
     * 否则异常会打断整批补报的处理。
     */
    public long insertAlert(String deviceId, int seq, String type, int level, String state,
                            String source, String evidenceJson, LocalDateTime triggeredAt) {
        KeyHolder kh = new GeneratedKeyHolder();
        jdbc.update(conn -> {
            var ps = conn.prepareStatement(
                    "INSERT INTO alert_event (device_id, seq, alert_type, level, state, source, evidence, "
                            + "triggered_at, received_at) VALUES (?,?,?,?,?,?,?,?,NOW(3))",
                    java.sql.Statement.RETURN_GENERATED_KEYS);
            ps.setString(1, deviceId);
            ps.setInt(2, seq);
            ps.setString(3, type);
            ps.setInt(4, level);
            ps.setString(5, state);
            ps.setString(6, source);
            ps.setString(7, evidenceJson);
            ps.setObject(8, triggeredAt);
            return ps;
        }, kh);
        Number key = kh.getKey();
        return key == null ? 0L : key.longValue();
    }

    /**
     * ACK：先追加流水、再改主表状态。
     *
     * ⚠️ 两条语句必须处在同一个事务里（调用方 AlertService.ack 有 @Transactional）。
     * 若自动提交，第一条成功、第二条失败就会留下"有 ACK 流水但事件还是 ALERTING"的记录，
     * 界面显示待处置、详情里却已经有人认领过，两边对不上。
     *
     * 第二条带 state IN ('PENDING','ALERTING') 条件，是幂等的第二道保险：
     * 重复调用影响 0 行而不是把 ACKED 覆盖回 ACKED（虽然结果一样，但影响行数能让调用方判断）。
     */
    public int ack(long eventId, long userId, String role, String note) {
        named.update("INSERT INTO alert_ack (event_id, action, user_id, role, remark) "
                        + "VALUES (:eid, 'ACK', :uid, :role, :note)",
                new MapSqlParameterSource()
                        .addValue("eid", eventId).addValue("uid", userId)
                        .addValue("role", role).addValue("note", note));
        return named.update("UPDATE alert_event SET state='ACKED' "
                        + "WHERE id = :eid AND state IN ('PENDING','ALERTING')",
                Map.of("eid", eventId));
    }

    /**
     * CLEAR：三步同一事务 —— 写处置流水 → 改终态 → 归档 safety_log。
     *
     * 顺序不能反：先改 state 再读 device_id/alert_type 仍然读得到，
     * 但如果先归档、后改状态，一旦状态更新失败，就会留下一条
     * "已归档但仍在待处置"的矛盾记录（首页红着，日志里说处理完了）。
     *
     * 更新条件用 state <> 'CLEARED' 而不是 IN (...)，是为了把
     * 「设备现场已解除但还没处置」的 ACKED 也能正常闭环。
     */
    public void clear(long eventId, long userId, String role, String result, String remark, String summary) {
        named.update("INSERT INTO alert_ack (event_id, action, user_id, role, result, remark) "
                        + "VALUES (:eid, 'CLEAR', :uid, :role, :result, :remark)",
                new MapSqlParameterSource()
                        .addValue("eid", eventId).addValue("uid", userId).addValue("role", role)
                        .addValue("result", result).addValue("remark", remark));
        named.update("UPDATE alert_event SET state='CLEARED', closed_at=NOW(3) "
                        + "WHERE id = :eid AND state <> 'CLEARED'",
                Map.of("eid", eventId));

        String deviceId = jdbc.queryForObject(
                "SELECT device_id FROM alert_event WHERE id = ?", String.class, eventId);
        String type = jdbc.queryForObject(
                "SELECT alert_type FROM alert_event WHERE id = ?", String.class, eventId);
        named.update("INSERT INTO safety_log (device_id, event_id, alert_type, summary, closed_at) "
                        + "VALUES (:did, :eid, :type, :summary, NOW(3))",
                new MapSqlParameterSource()
                        .addValue("did", deviceId).addValue("eid", eventId)
                        .addValue("type", type).addValue("summary", summary));
    }

    // ---------------- 读 ----------------

    /**
     * 游标分页：按 (received_at, id) 倒序。
     * 补报的旧告警会插到列表靠前位置，所以翻页绝不能用 offset（4.4.2）。
     */
    public List<AlertRow> page(String deviceId, List<String> types, Integer level, String state,
                               LocalDateTime cursorTs, Long cursorId, int limitPlusOne) {
        StringBuilder sql = new StringBuilder("""
                SELECT e.id, e.device_id, e.alert_type, e.level, e.state, e.source, e.evidence,
                       e.triggered_at, e.received_at, e.delivered_late, e.duration_sec, e.closed_at,
                       e.device_cleared_at,
                       JSON_UNQUOTE(JSON_EXTRACT(e.evidence, '$.cause')) AS cause,
                       (SELECT MIN(a.created_at) FROM alert_ack a
                         WHERE a.event_id = e.id AND a.action = 'ACK') AS acked_at,
                       (SELECT a.result FROM alert_ack a
                         WHERE a.event_id = e.id AND a.action = 'CLEAR'
                         ORDER BY a.id DESC LIMIT 1) AS clear_result
                  FROM alert_event e
                 WHERE e.device_id = :did
                """);
        MapSqlParameterSource ps = new MapSqlParameterSource().addValue("did", deviceId);

        if (types != null && !types.isEmpty()) {
            sql.append(" AND e.alert_type IN (:types) ");
            ps.addValue("types", types);
        }
        if (level != null) {
            sql.append(" AND e.level = :level ");
            ps.addValue("level", level);
        }
        if (state != null && !state.isBlank()) {
            sql.append(" AND e.state = :state ");
            ps.addValue("state", state);
        }
        if (cursorTs != null && cursorId != null) {
            sql.append(" AND (e.received_at < :cts OR (e.received_at = :cts AND e.id < :cid)) ");
            ps.addValue("cts", cursorTs).addValue("cid", cursorId);
        }
        sql.append(" ORDER BY e.received_at DESC, e.id DESC LIMIT :lim ");
        ps.addValue("lim", limitPlusOne);

        return named.query(sql.toString(), ps, (rs, i) -> new AlertRow(
                rs.getLong("id"), rs.getString("device_id"), rs.getString("alert_type"),
                rs.getInt("level"), rs.getString("state"), rs.getString("source"),
                rs.getString("evidence"), rs.getString("cause"),
                rs.getObject("triggered_at", LocalDateTime.class),
                rs.getObject("received_at", LocalDateTime.class),
                rs.getBoolean("delivered_late"),
                (Integer) rs.getObject("duration_sec"),
                rs.getObject("acked_at", LocalDateTime.class),
                rs.getObject("closed_at", LocalDateTime.class),
                rs.getString("clear_result"),
                rs.getObject("device_cleared_at", LocalDateTime.class)));
    }

    public AlertRow detail(long eventId) {
        List<AlertRow> rows = jdbc.query(
                "SELECT e.*, JSON_UNQUOTE(JSON_EXTRACT(e.evidence, '$.cause')) AS cause, "
                        + " (SELECT MIN(a.created_at) FROM alert_ack a "
                        + " WHERE a.event_id = e.id AND a.action='ACK') AS acked_at, "
                        + " (SELECT a.result FROM alert_ack a WHERE a.event_id = e.id AND a.action='CLEAR' "
                        + "  ORDER BY a.id DESC LIMIT 1) AS clear_result "
                        + "FROM alert_event e WHERE e.id = ?",
                (rs, i) -> new AlertRow(rs.getLong("id"), rs.getString("device_id"),
                        rs.getString("alert_type"), rs.getInt("level"), rs.getString("state"),
                        rs.getString("source"), rs.getString("evidence"), rs.getString("cause"),
                        rs.getObject("triggered_at", LocalDateTime.class),
                        rs.getObject("received_at", LocalDateTime.class),
                        rs.getBoolean("delivered_late"),
                        (Integer) rs.getObject("duration_sec"),
                        rs.getObject("acked_at", LocalDateTime.class),
                        rs.getObject("closed_at", LocalDateTime.class),
                        rs.getString("clear_result"),
                        rs.getObject("device_cleared_at", LocalDateTime.class)),
                eventId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public String deviceOfEvent(long eventId) {
        List<String> rows = jdbc.query("SELECT device_id FROM alert_event WHERE id = ?",
                (rs, i) -> rs.getString(1), eventId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public List<AckRow> acks(long eventId) {
        return jdbc.query(
                "SELECT a.action, a.role, u.nickname AS by_name, a.created_at "
                        + "FROM alert_ack a LEFT JOIN app_user u ON u.id = a.user_id "
                        + "WHERE a.event_id = ? ORDER BY a.id",
                (rs, i) -> new AckRow(rs.getString("action"), rs.getString("role"),
                        rs.getString("by_name"), rs.getObject("created_at", LocalDateTime.class)),
                eventId);
    }

    public List<LogRow> logs(String deviceId, LocalDateTime cursorTs, Long cursorId, int limitPlusOne) {
        StringBuilder sql = new StringBuilder(
                "SELECT id, event_id, alert_type, summary, closed_at FROM safety_log WHERE device_id = :did ");
        MapSqlParameterSource ps = new MapSqlParameterSource().addValue("did", deviceId);
        if (cursorTs != null && cursorId != null) {
            sql.append(" AND (closed_at < :cts OR (closed_at = :cts AND id < :cid)) ");
            ps.addValue("cts", cursorTs).addValue("cid", cursorId);
        }
        sql.append(" ORDER BY closed_at DESC, id DESC LIMIT :lim ");
        ps.addValue("lim", limitPlusOne);
        return named.query(sql.toString(), ps, (rs, i) -> {
            // event_id 是 BIGINT UNSIGNED，驱动给的是 BigInteger，
            // 直接 (Long) 强转会 ClassCastException（表现为整个 /logs 500）。必须走 getLong + wasNull。
            long ev = rs.getLong("event_id");
            Long eventId = rs.wasNull() ? null : ev;
            return new LogRow(rs.getLong("id"), eventId, rs.getString("alert_type"),
                    rs.getString("summary"), rs.getObject("closed_at", LocalDateTime.class));
        });
    }

    // ---------------- 统计 ----------------

    public List<StatRow> statsDaily(String deviceId, java.time.LocalDate from, java.time.LocalDate to) {
        return named.query(
                "SELECT stat_date, activity_count, hour_dist, first_active, last_active, night_wakeups, mom_change "
                        + "FROM activity_daily WHERE device_id = :did AND stat_date BETWEEN :f AND :t "
                        + "ORDER BY stat_date",
                Map.of("did", deviceId, "f", from, "t", to),
                (rs, i) -> new StatRow(rs.getObject("stat_date", java.time.LocalDate.class),
                        rs.getInt("activity_count"), rs.getString("hour_dist"),
                        rs.getString("first_active"), rs.getString("last_active"),
                        rs.getInt("night_wakeups"), rs.getBigDecimal("mom_change")));
    }

    public Map<String, Integer> countByType(String deviceId, LocalDateTime from, LocalDateTime to) {
        Map<String, Integer> m = new HashMap<>();
        List<Map<String, Object>> rows = named.queryForList(
                "SELECT alert_type, COUNT(*) AS c FROM alert_event "
                        + "WHERE device_id = :did AND triggered_at >= :f AND triggered_at < :t "
                        + "GROUP BY alert_type",
                Map.of("did", deviceId, "f", from, "t", to));
        for (Map<String, Object> row : rows) {
            m.put(String.valueOf(row.get("alert_type")),
                    ((Number) row.get("c")).intValue());
        }
        return m;
    }

    public int countAlerts(String deviceId, LocalDateTime from, LocalDateTime to) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did AND triggered_at >= :f AND triggered_at < :t",
                Map.of("did", deviceId, "f", from, "t", to), Integer.class);
        return n == null ? 0 : n;
    }

    /** 同类型是否还有未闭环的告警（防止模拟上报每拍都新建一条） */
    public int countOpen(String deviceId, String type) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did AND alert_type = :type "
                        + "AND state IN ('PENDING','ALERTING')",
                Map.of("did", deviceId, "type", type), Integer.class);
        return n == null ? 0 : n;
    }

    /**
     * 同类型是否还有「家属没写处置结果」的告警，<b>含已确认（ACKED）</b>。
     *
     * <p>给定时任务去重用。不能直接用 {@link #countOpen}：家属点了「我这就联系」之后
     * 状态变 ACKED 但事件还没处置完，用 countOpen 查会得到 0，于是定时任务
     * 每分钟再建一条 —— 表现就是「无活动告警刷屏」。
     * {@code DeviceOnlineJob} 里手写了同样的条件，那边是历史写法，语义一致。
     */
    public int countUnresolved(String deviceId, String type) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did AND alert_type = :type "
                        + "AND state IN ('PENDING','ALERTING','ACKED')",
                Map.of("did", deviceId, "type", type), Integer.class);
        return n == null ? 0 : n;
    }

    /** 这台设备是否还有任何未闭环告警 —— 全关了才把 home_status 降回 0 */
    public int countOpenAny(String deviceId) {        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did "
                        + "AND state IN ('PENDING','ALERTING','ACKED')",
                Map.of("did", deviceId), Integer.class);
        return n == null ? 0 : n;
    }

    /**
     * 同一时刻、同类型的设备事件是否已经入过库。
     *
     * <p>设备 {@code seq} 是「上电后从 1 开始」的，重启后会和历史行撞 UNIQUE(device_id, seq)；
     * 撞车后不能一律当重复丢掉 —— 先用 (device_id, type, triggered_at) 判断
     * 到底是不是同一条事件的重发。
     */
    public boolean existsEvent(String deviceId, String type, LocalDateTime triggeredAt) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did AND alert_type = :type "
                        + "AND triggered_at = :at",
                Map.of("did", deviceId, "type", type, "at", triggeredAt), Integer.class);
        return n != null && n > 0;
    }

    /**
     * 设备端解除：只标记「现场已解除」，**刻意不改 state**。
     *
     * <p>为什么不能直接写成 CLEARED：
     * 老人按 K3 取消、或环境读数回落，说明的是<b>现场不再危险</b>，
     * 但不等于<b>有人处理过</b>。家属可能还不知道刚才响过 ——
     * 撤销权归现场（§8.5），处置记录归监护人。
     *
     * <p>所以这里只写 {@code device_cleared_at} 与 {@code duration_sec}，
     * 事件继续留在「待处置」，直到家属填处置结果（{@link #clear}）才变 CLEARED。
     *
     * <p>{@code COALESCE}：重复的 OFF（补报 / 断线重连重发）不覆盖第一次解除时刻。
     */
    public int markDeviceCleared(String deviceId, String type) {
        return named.update(
                "UPDATE alert_event SET "
                        + " device_cleared_at = COALESCE(device_cleared_at, NOW(3)), "
                        + " duration_sec = IFNULL(duration_sec, TIMESTAMPDIFF(SECOND, triggered_at, NOW(3))) "
                        + "WHERE device_id = :did AND alert_type = :type "
                        + "AND state IN ('PENDING','ALERTING','ACKED')",
                Map.of("did", deviceId, "type", type));
    }

    /**
     * 同上，但只标记某一来源。
     * 服务端阈值判定「读数恢复」时只标自己那条 {@code SERVER}，
     * <b>不碰固件的 {@code DEVICE} 那条</b> —— 固件的 OFF 还没来。
     */
    public int markDeviceClearedBySource(String deviceId, String type, String source) {
        return named.update(
                "UPDATE alert_event SET "
                        + " device_cleared_at = COALESCE(device_cleared_at, NOW(3)), "
                        + " duration_sec = IFNULL(duration_sec, TIMESTAMPDIFF(SECOND, triggered_at, NOW(3))) "
                        + "WHERE device_id = :did AND alert_type = :type AND source = :src "
                        + "AND state IN ('PENDING','ALERTING','ACKED')",
                Map.of("did", deviceId, "type", type, "src", source));
    }

    /**
     * 现场重新触发：把「设备已解除」标记清掉，事件回到「现场告警中」。
     *
     * <p>典型场景：老人按 K3 求助 → 又按一下取消 → 过一会儿再按一次。
     * 幂等检查（{@code countOpen > 0}）不能变成"再也不管"，
     * 否则第二次求助会被当成重复消息丢掉，App 也就不会重新拉整屏。
     *
     * @return 真正被重置的条数（没有解除标记时返回 0，调用方据此决定要不要推消息）
     */
    public int reopenDevice(String deviceId, String type) {
        return named.update(
                "UPDATE alert_event SET device_cleared_at = NULL "
                        + "WHERE device_id = :did AND alert_type = :type "
                        + "AND state IN ('PENDING','ALERTING','ACKED') "
                        + "AND device_cleared_at IS NOT NULL",
                Map.of("did", deviceId, "type", type));
    }

    /**
     * 把「固件 env 合并告警」改判成可燃气。
     *
     * <p>固件只有一条 {@code env}（板端 MQ-2 分不清烟雾与可燃气，§8.14），
     * 它到达时属性上报往往还没到（MQTT 两条不同 topic，顺序不保证），
     * 服务端只能先记成 {@code ENV_ABNORMAL}。等属性上报的 gas 读数确认超标，
     * **把这条改判**成 {@code GAS_SMOKE} —— 而不是再加一条，
     * 否则一次可燃气超标会出现「温度/湿度异常」+「可燃气异常」两条，家属看不懂。
     *
     * @param withinSeconds 只改判这个时间窗内刚触发的（避免把历史温湿度告警翻案）
     */
    public int retypeEnvToGas(String deviceId, int withinSeconds) {
        return named.update(
                "UPDATE alert_event SET alert_type = 'GAS_SMOKE' "
                        + "WHERE device_id = :did AND alert_type = 'ENV_ABNORMAL' "
                        + "AND source = 'DEVICE' AND state IN ('PENDING','ALERTING','ACKED') "
                        + "AND TIMESTAMPDIFF(SECOND, triggered_at, NOW(3)) <= :sec "
                        // 只改「老固件」留下的记录（evidence 里没有 cause）。
                        // 新固件会写明 cause，temp / humi 是确定的，不能再被改判成可燃气。
                        + "AND JSON_EXTRACT(evidence, '$.cause') IS NULL",
                Map.of("did", deviceId, "sec", withinSeconds));
    }

    /** 同类型、同来源是否已有未闭环告警（阈值判定用，避免每 10 秒建一条） */
    public int countOpenBySource(String deviceId, String type, String source) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = :did AND alert_type = :type "
                        + "AND source = :src AND state IN ('PENDING','ALERTING')",
                Map.of("did", deviceId, "type", type, "src", source), Integer.class);
        return n == null ? 0 : n;
    }

    public List<String> typesOf(String deviceId) {
        return new ArrayList<>(countByType(deviceId,
                LocalDateTime.of(1970, 1, 1, 0, 0), LocalDateTime.of(2100, 1, 1, 0, 0)).keySet());
    }
}
