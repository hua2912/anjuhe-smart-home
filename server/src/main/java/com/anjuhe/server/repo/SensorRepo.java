package com.anjuhe.server.repo;

import java.time.LocalDateTime;
import java.util.List;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.stereotype.Repository;

/**
 * 终端（开发板）下挂的传感器子设备。
 *
 * <p>这张表由服务端在收到属性上报时自动维护（见 SensorService），客户端不插入。
 * 人只能改「名字 / 安装位置」—— 传感器档案本身是设备事实，不该由 App 编。
 */
@Repository
public class SensorRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public SensorRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record SensorRow(long id, String deviceId, String sensorKey, String sensorType,
                            String displayName, String installLocation,
                            String lastReading, LocalDateTime lastSeenAt,
                            String source, LocalDateTime lastActiveAt) {

        /** 外部独立传感器：有自己的心跳，在线看自己的 last_seen_at，不看终端 */
        public boolean external() {
            return SRC_EXT.equals(source);
        }
    }

    /** 板载：读数来自 device_shadow，由 SensorService 维护 */
    public static final String SRC_BOARD = "BOARD";
    /** 外部：自己联网上报（POST /api/ext/ingest），有独立 token 与心跳 */
    public static final String SRC_EXT = "EXT";

    private static final String COLS =
            "id, device_id, sensor_key, sensor_type, display_name, install_location, "
                    + "last_reading, last_seen_at, source, last_active_at";

    private static SensorRow map(java.sql.ResultSet rs, int i) throws java.sql.SQLException {
        return new SensorRow(rs.getLong("id"), rs.getString("device_id"),
                rs.getString("sensor_key"), rs.getString("sensor_type"),
                rs.getString("display_name"), rs.getString("install_location"),
                rs.getString("last_reading"),
                rs.getObject("last_seen_at", LocalDateTime.class),
                rs.getString("source"),
                rs.getObject("last_active_at", LocalDateTime.class));
    }

    /** 某台终端下的全部传感器（按建表顺序：温湿度、可燃气、光照、人体、门磁、跌倒、按钮） */
    public List<SensorRow> listOf(String deviceId) {
        return jdbc.query("SELECT " + COLS + " FROM device_sensor WHERE device_id = ? ORDER BY id",
                SensorRepo::map, deviceId);
    }

    public SensorRow find(String deviceId, String sensorKey) {
        List<SensorRow> rows = jdbc.query(
                "SELECT " + COLS + " FROM device_sensor WHERE device_id = ? AND sensor_key = ?",
                SensorRepo::map, deviceId, sensorKey);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 按上报令牌找传感器（外部传感器唯一入口） */
    public SensorRow findByToken(String token) {
        List<SensorRow> rows = jdbc.query(
                "SELECT " + COLS + " FROM device_sensor WHERE ingest_token = ?",
                SensorRepo::map, token);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /**
     * 建一条外部传感器档案（带 token）。
     *
     * <p>只有服务端建 —— 与板载传感器「客户端不能凭空造」同一条原则：
     * 家属在 App 里点「添加外部传感器」，服务端生成 key 与 token，App 只能看到结果。
     *
     * @throws org.springframework.dao.DuplicateKeyException 该 key 已存在
     */
    public void insertExt(String deviceId, String key, String type, String name,
                          String location, String token) {
        jdbc.update("INSERT INTO device_sensor "
                        + "(device_id, sensor_key, sensor_type, display_name, install_location, source, ingest_token) "
                        + "VALUES (?, ?, ?, ?, ?, 'EXT', ?)",
                deviceId, key, type, name, location, token);
    }

    /**
     * 写一条读数。
     *
     * <p>首次出现时用默认名字与默认位置建档；之后只更新读数与时间 ——
     * 人改过的名字不能被每 10 秒一次的上报刷回默认值，所以 UPDATE 里不碰 display_name。
     */
    public void upsertReading(String deviceId, String key, String type,
                              String defaultName, String defaultLocation, String reading) {
        named.update("INSERT INTO device_sensor "
                        + "(device_id, sensor_key, sensor_type, display_name, install_location, "
                        + " last_reading, last_seen_at) "
                        + "VALUES (:did, :k, :t, :n, :loc, :v, NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE "
                        + " last_reading = COALESCE(:v, last_reading), last_seen_at = NOW(3)",
                new MapSqlParameterSource()
                        .addValue("did", deviceId)
                        .addValue("k", key)
                        .addValue("t", type)
                        .addValue("n", defaultName)
                        .addValue("loc", defaultLocation)
                        .addValue("v", reading));
    }

    /**
     * 外部传感器上报一次读数。
     *
     * <p>三件事一次做完，避免多一条 UPDATE 就要多一次往返（设备是弱网，能省就省）：
     * <ul>
     *   <li>{@code last_seen_at}：每次上报都刷新 —— 这就是外部传感器的「心跳」，
     *       在线判定看它（见 SensorService.list），不看终端；</li>
     *   <li>{@code last_reading}：给界面看的「有人 / 无人」；</li>
     *   <li>{@code last_active_at}：<b>只在有人时</b>前移。它是 NO_ACTIVITY 的计时起点，
     *       上报「无人」不能刷新它，否则人一直不动、传感器每 10 秒报一次无人，
     *       计时起点被一直推到"现在"，永远判不出「长时间无活动」。</li>
     * </ul>
     *
     * @param active 本次是否测到活动（presence=ON）
     * @return 影响行数（0 = token 对应的记录已被删掉）
     */
    public int markExt(String deviceId, String key, String reading, boolean active) {
        return jdbc.update(
                "UPDATE device_sensor SET last_reading = ?, last_seen_at = NOW(3), "
                        + "       last_active_at = IF(?, NOW(3), last_active_at) "
                        + "WHERE device_id = ? AND sensor_key = ?",
                reading, active, deviceId, key);
    }

    /**
     * 所有外部人体传感器（NO_ACTIVITY 判定的输入）。
     *
     * <p>只取 {@code PRESENCE}：无活动判定只对人体感应有意义，
     * 温度/门磁那几项「不变」是常态，拿去判无活动会天天误报。
     */
    public List<SensorRow> listExtPresence() {
        return jdbc.query("SELECT " + COLS + " FROM device_sensor "
                        + "WHERE source = 'EXT' AND sensor_type = 'PRESENCE' ORDER BY id",
                SensorRepo::map);
    }

    /**
     * 终端换了安装位置时，把「仍然继承终端位置」的传感器一起搬过去。
     *
     * <p>只改 {@code install_location} 仍等于旧终端位置的记录：手动给某个传感器单独设过的位置
     * 与旧终端位置本来就不相等，不会被误覆盖。
     */
    public int followDeviceLocation(String deviceId, String oldLocation, String newLocation) {
        if (newLocation == null || newLocation.equals(oldLocation)) {
            return 0;
        }
        if (oldLocation == null || oldLocation.isEmpty()) {
            // 终端原先没填位置，没有「继承值」可判断，只把同样空着的补齐
            return jdbc.update("UPDATE device_sensor SET install_location = ? "
                            + "WHERE device_id = ? AND (install_location IS NULL OR install_location = '')",
                    newLocation, deviceId);
        }
        return jdbc.update("UPDATE device_sensor SET install_location = ? "
                        + "WHERE device_id = ? AND install_location = ?",
                newLocation, deviceId, oldLocation);
    }

    /** 改名 / 改安装位置（仅 owner，校验在 Service 层） */
    public void rename(String deviceId, String key, String name, String location) {
        named.update("UPDATE device_sensor SET "
                        + " display_name = COALESCE(:n, display_name), "
                        + " install_location = COALESCE(:loc, install_location) "
                        + "WHERE device_id = :did AND sensor_key = :k",
                new MapSqlParameterSource()
                        .addValue("did", deviceId)
                        .addValue("k", key)
                        .addValue("n", name)
                        .addValue("loc", location));
    }
}
