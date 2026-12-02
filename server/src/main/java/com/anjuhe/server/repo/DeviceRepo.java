package com.anjuhe.server.repo;

import java.math.BigDecimal;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.stereotype.Repository;

/** 设备档案、状态影子、家的安全等级 */
@Repository
public class DeviceRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    /**
     * 「在线」的判定条件 —— <b>不是直接读 device_shadow.online</b>。
     *
     * <p>那一列是个**粘性标记**：上报时写 1，设备再也没上报时没人会把它改回 0
     * （固件是长连接 MQTT，掉电/断网不会发任何"我下线了"的消息）。
     * 实测设备断电 10 小时后，`online` 仍是 1，App 上就一直显示"在线"。
     *
     * <p>所以在线 = 标记为 1 <b>且</b> 最近 {@code offline-timeout-sec} 秒内有过上报。
     * 固件属性上报 10 秒一次，默认 90 秒 ≈ 9 个上报周期：偶发丢一两包不会误判，
     * 又能在掉线后一分半内变成"离线"。
     *
     * <p>表别名固定为 {@code s}（device_shadow）。
     */
    private final String onlinePredicate;

    public DeviceRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named,
                      @Value("${anjuhe.device.offline-timeout-sec:90}") int offlineTimeoutSec) {
        this.jdbc = jdbc;
        this.named = named;
        this.onlinePredicate = "(IFNULL(s.online,0) = 1 AND s.updated_at >= NOW(3) - INTERVAL "
                + offlineTimeoutSec + " SECOND)";
    }

    public record DeviceRow(String deviceId, String displayName, String installLocation,
                            String elderName, String elderAddress, String elderPhone,
                            String bindState, boolean online, int homeLevel, LocalDateTime lastSeenAt) {
    }

    public record ShadowRow(String deviceId, boolean online, BigDecimal temperature, BigDecimal humidity,
                            BigDecimal illumination, BigDecimal gas, String presence,
                            BigDecimal accelX, BigDecimal accelY, BigDecimal accelZ, BigDecimal accelMag,
                            String fallStatus, String k3Status, String doorStatus, LocalDateTime updatedAt) {
    }

    public record HomeStatusRow(int level, String reason, LocalDateTime since) {
    }

    public record ActiveAlertRow(long id, String type, int level, String state, LocalDateTime triggeredAt) {
    }

    // ---------------- 设备档案 ----------------

    public DeviceRow findByDeviceId(String deviceId) {
        List<DeviceRow> rows = jdbc.query(
                "SELECT d.device_id, d.display_name, d.install_location, "
                        + "       d.elder_name, d.elder_address, d.elder_phone, d.bind_state, "
                        + "       " + onlinePredicate + " AS online, IFNULL(h.level,0) AS home_level, s.updated_at "
                        + "FROM device d LEFT JOIN device_shadow s ON s.device_id = d.device_id "
                        + "LEFT JOIN home_status h ON h.device_id = d.device_id "
                        + "WHERE d.device_id = ?",
                (rs, i) -> new DeviceRow(rs.getString("device_id"), rs.getString("display_name"),
                        rs.getString("install_location"),
                        rs.getString("elder_name"), rs.getString("elder_address"), rs.getString("elder_phone"),
                        rs.getString("bind_state"),
                        rs.getBoolean("online"), rs.getInt("home_level"),
                        rs.getObject("updated_at", LocalDateTime.class)),
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 某个用户能看到的设备（按绑定）；GRID / PROPERTY 的 display_name 在 Service 层脱敏 */
    public List<DeviceRow> listForUser(long userId) {
        return named.query(
                "SELECT d.device_id, d.display_name, d.install_location, "
                        + "       d.elder_name, d.elder_address, d.elder_phone, d.bind_state, "
                        + "       " + onlinePredicate + " AS online, IFNULL(h.level,0) AS home_level, s.updated_at "
                        + "FROM device d "
                        + "JOIN user_device_binding b ON b.device_id = d.device_id "
                        + "LEFT JOIN device_shadow s ON s.device_id = d.device_id "
                        + "LEFT JOIN home_status h ON h.device_id = d.device_id "
                        + "WHERE b.user_id = :uid AND b.unbound_at IS NULL AND d.bind_state <> 'REMOVED' "
                        + "GROUP BY d.device_id, d.display_name, d.install_location, "
                        + "         d.elder_name, d.elder_address, d.elder_phone, d.bind_state, "
                        + "         s.online, h.level, s.updated_at "
                        + "ORDER BY d.id",
                Map.of("uid", userId),
                (rs, i) -> new DeviceRow(rs.getString("device_id"), rs.getString("display_name"),
                        rs.getString("install_location"),
                        rs.getString("elder_name"), rs.getString("elder_address"), rs.getString("elder_phone"),
                        rs.getString("bind_state"),
                        rs.getBoolean("online"), rs.getInt("home_level"),
                        rs.getObject("updated_at", LocalDateTime.class)));
    }

    public void insertDevice(String deviceId, String displayName, String installLocation) {
        named.update("INSERT INTO device (device_id, display_name, install_location, bind_state, bound_at) "
                        + "VALUES (:did, :name, :loc, 'PENDING_REPORT', NULL)",
                Map.of("did", deviceId,
                        "name", displayName == null ? "" : displayName,
                        "loc", installLocation == null ? "" : installLocation));
    }

    /**
     * 改设备名 / 安装位置。两个字段都可为 null —— COALESCE 只覆盖传了值的那个。
     */
    public void updateBasic(String deviceId, String displayName, String installLocation) {
        named.update("UPDATE device SET "
                        + " display_name     = COALESCE(:name, display_name), "
                        + " install_location = COALESCE(:loc,  install_location) "
                        + "WHERE device_id = :did",
                new MapSqlParameterSource()
                        .addValue("did", deviceId)
                        .addValue("name", displayName)
                        .addValue("loc", installLocation));
    }

    /**
     * 更新老人档案。三个字段都可为 null —— 用 COALESCE 只覆盖传了值的那个，
     * 这样「只改住址」不会被误清空姓名和电话。
     */
    public void updateElder(String deviceId, String name, String address, String phone) {
        named.update("UPDATE device SET "
                        + " elder_name    = COALESCE(:name,  elder_name), "
                        + " elder_address = COALESCE(:addr,  elder_address), "
                        + " elder_phone   = COALESCE(:phone, elder_phone) "
                        + "WHERE device_id = :did",
                new MapSqlParameterSource()
                        .addValue("did", deviceId)
                        .addValue("name", name)
                        .addValue("addr", address)
                        .addValue("phone", phone));
    }

    public void markBound(String deviceId) {        // 时间一律交给数据库 NOW(3)：连接串是 UTC，Java 侧 LocalDateTime.now() 是 +08:00 墙钟，直接写会偏 8 小时
        jdbc.update("UPDATE device SET bind_state='BOUND', bound_at=NOW(3) WHERE device_id=?", deviceId);
    }

    public void markRemoved(String deviceId) {
        jdbc.update("UPDATE device SET bind_state='REMOVED' WHERE device_id=?", deviceId);
    }

    // ---------------- 影子 ----------------

    public ShadowRow shadowOf(String deviceId) {
        List<ShadowRow> rows = jdbc.query(
                // online 列不会在设备断电后自动归零，这里必须使用带新鲜度窗口的判据
                "SELECT s.*, " + onlinePredicate + " AS online_fresh "
                        + "FROM device_shadow s WHERE s.device_id = ?",
                (rs, i) -> new ShadowRow(rs.getString("device_id"), rs.getBoolean("online_fresh"),
                        rs.getBigDecimal("temperature"), rs.getBigDecimal("humidity"),
                        rs.getBigDecimal("illumination"), rs.getBigDecimal("gas"),
                        rs.getString("presence"),
                        rs.getBigDecimal("accel_x"), rs.getBigDecimal("accel_y"), rs.getBigDecimal("accel_z"),
                        rs.getBigDecimal("accel_mag"),
                        rs.getString("fall_status"), rs.getString("k3_status"), rs.getString("door_status"),
                        rs.getObject("updated_at", LocalDateTime.class)),
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /**
     * 上报写影子：null 字段用 COALESCE 保留旧值。
     *
     * 为什么必须「只更新出现过的字段」：固件属性是可变集合 ——
     * accelMag&lt;0 那一拍 4 个加速度属性整组不报、IOT_REPORT_DOOR_STATUS 关掉时 doorStatus 不报，
     * 整行覆盖会把上一拍的好值刷成 NULL（App 曲线断点）。
     */
    public void upsertShadow(String deviceId, BigDecimal temperature, BigDecimal humidity,
                             BigDecimal illumination, BigDecimal gas, String presence,
                             BigDecimal accelX, BigDecimal accelY, BigDecimal accelZ, BigDecimal accelMag,
                             String fallStatus, String k3Status, String doorStatus, boolean online) {
        // 注意：Map.of 不接受 null 值，而这里的读数大多可能为 null，必须用 MapSqlParameterSource
        MapSqlParameterSource ps = new MapSqlParameterSource()
                .addValue("did", deviceId)
                .addValue("t", temperature)
                .addValue("h", humidity)
                .addValue("l", illumination)
                .addValue("g", gas)
                .addValue("p", presence)
                .addValue("ax", accelX)
                .addValue("ay", accelY)
                .addValue("az", accelZ)
                .addValue("am", accelMag)
                .addValue("fs", fallStatus)
                .addValue("k3", k3Status)
                .addValue("door", doorStatus)
                .addValue("on", online);

        named.update("INSERT INTO device_shadow "
                        + "(device_id, temperature, humidity, illumination, gas, presence, "
                        + " accel_x, accel_y, accel_z, accel_mag, fall_status, k3_status, door_status, online, updated_at) "
                        + "VALUES (:did, :t, :h, :l, :g, :p, :ax, :ay, :az, :am, :fs, :k3, :door, :on, NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE "
                        + " temperature=COALESCE(:t, temperature), humidity=COALESCE(:h, humidity), "
                        + " illumination=COALESCE(:l, illumination), gas=COALESCE(:g, gas), "
                        + " presence=COALESCE(:p, presence), "
                        + " accel_x=COALESCE(:ax, accel_x), accel_y=COALESCE(:ay, accel_y), "
                        + " accel_z=COALESCE(:az, accel_z), accel_mag=COALESCE(:am, accel_mag), "
                        + " fall_status=COALESCE(:fs, fall_status), k3_status=COALESCE(:k3, k3_status), "
                        + " door_status=COALESCE(:door, door_status), "
                        + " online=:on, updated_at=NOW(3)",
                ps);
    }

    public void touchOnline(String deviceId, boolean online) {
        jdbc.update("UPDATE device_shadow SET online=?, updated_at=NOW(3) WHERE device_id=?",
                online, deviceId);
    }

    // ---------------- 家的状态 ----------------

    public HomeStatusRow homeStatusOf(String deviceId) {
        List<HomeStatusRow> rows = jdbc.query(
                "SELECT level, reason, since FROM home_status WHERE device_id = ?",
                (rs, i) -> new HomeStatusRow(rs.getInt("level"), rs.getString("reason"),
                        rs.getObject("since", LocalDateTime.class)),
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public void setHomeLevel(String deviceId, int level, String reason) {
        named.update("INSERT INTO home_status (device_id, level, reason, since, updated_at) "
                        + "VALUES (:did, :lv, :rs, NOW(3), NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE "
                        // ⚠️ since 必须写在 level/reason 之前！MySQL 的 ON DUPLICATE KEY UPDATE
                        //    按从左到右求值，且右侧引用的列是"已被前面赋值覆盖"的值：
                        //    若先写 level=:lv，后面 IF(level<>:lv) 恒为 false，since 永远停在第一次的值，
                        //    表现为首页「跌倒已持续 2 天」这种明显错误。
                        //    reason 也纳入比较：ENV_ABNORMAL → GAS_SMOKE 层级都是 2，但原因变了要重置起点。
                        + " since=IF(NOT(level <=> :lv) OR NOT(reason <=> :rs), NOW(3), since), "
                        + " level=:lv, reason=:rs, updated_at=NOW(3)",
                Map.of("did", deviceId, "lv", level, "rs", reason));
    }

    public ActiveAlertRow activeAlertOf(String deviceId) {
        List<ActiveAlertRow> rows = jdbc.query(
                "SELECT id, alert_type, level, state, triggered_at FROM alert_event "
                        + "WHERE device_id = ? AND state IN ('PENDING','ALERTING') "
                        + "ORDER BY level DESC, triggered_at DESC LIMIT 1",
                (rs, i) -> new ActiveAlertRow(rs.getLong("id"), rs.getString("alert_type"),
                        rs.getInt("level"), rs.getString("state"),
                        rs.getObject("triggered_at", LocalDateTime.class)),
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }
}
