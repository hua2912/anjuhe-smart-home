package com.anjuhe.server.repo;

import java.math.BigDecimal;
import java.time.LocalDateTime;
import java.util.List;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.stereotype.Repository;

/**
 * 设备阈值：期望值（家属设的）与生效值（设备回报的）分开存。
 *
 * <p>只存一个值会出现「App 显示 40℃，板子仍按 35℃ 报警」这种最伤信任的错位；
 * 下发是异步的，设备还可能离线，所以必须能表达「已下发但还没确认」。
 */
@Repository
public class ThresholdRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public ThresholdRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record Row(String deviceId, BigDecimal tempHigh, BigDecimal humiHigh, BigDecimal gasHigh,
                      BigDecimal appliedTempHigh, BigDecimal appliedHumiHigh, BigDecimal appliedGasHigh,
                      String status, String lastError, Long updatedBy,
                      LocalDateTime updatedAt, LocalDateTime appliedAt) {
    }

    public Row find(String deviceId) {
        List<Row> rows = jdbc.query(
                "SELECT device_id, temp_high, humi_high, gas_high, "
                        + "       applied_temp_high, applied_humi_high, applied_gas_high, "
                        + "       status, last_error, updated_by, updated_at, applied_at "
                        + "FROM device_threshold WHERE device_id = ?",
                (rs, i) -> {
                    long by = rs.getLong("updated_by");
                    Long updatedBy = rs.wasNull() ? null : by;
                    return new Row(rs.getString("device_id"),
                            rs.getBigDecimal("temp_high"), rs.getBigDecimal("humi_high"), rs.getBigDecimal("gas_high"),
                            rs.getBigDecimal("applied_temp_high"), rs.getBigDecimal("applied_humi_high"),
                            rs.getBigDecimal("applied_gas_high"),
                            rs.getString("status"), rs.getString("last_error"), updatedBy,
                            rs.getObject("updated_at", LocalDateTime.class),
                            rs.getObject("applied_at", LocalDateTime.class));
                },
                deviceId);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 保存期望值；不动 applied_*，等设备回报再覆盖 */
    public void saveDesired(String deviceId, BigDecimal temp, BigDecimal humi, BigDecimal gas,
                            long userId, String status, String error) {
        named.update("INSERT INTO device_threshold "
                        + "(device_id, temp_high, humi_high, gas_high, status, last_error, updated_by, updated_at) "
                        + "VALUES (:did, :t, :h, :g, :st, :err, :by, NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE temp_high=:t, humi_high=:h, gas_high=:g, "
                        + "  status=:st, last_error=:err, updated_by=:by, updated_at=NOW(3)",
                new MapSqlParameterSource()
                        .addValue("did", deviceId).addValue("t", temp).addValue("h", humi)
                        .addValue("g", gas).addValue("st", status).addValue("err", error)
                        .addValue("by", userId));
    }

    /** 只改状态（下发成功/失败），期望值不变 */
    public void markStatus(String deviceId, String status, String error) {
        named.update("UPDATE device_threshold SET status = :st, last_error = :err WHERE device_id = :did",
                new MapSqlParameterSource().addValue("did", deviceId)
                        .addValue("st", status).addValue("err", error));
    }

    /** 设备回报的生效值：以设备为准，覆盖 applied_* */
    public void applyReport(String deviceId, BigDecimal temp, BigDecimal humi, BigDecimal gas) {
        named.update("INSERT INTO device_threshold "
                        + "(device_id, applied_temp_high, applied_humi_high, applied_gas_high, "
                        + " status, last_error, applied_at) "
                        + "VALUES (:did, :t, :h, :g, 'APPLIED', NULL, NOW(3)) "
                        + "ON DUPLICATE KEY UPDATE applied_temp_high=:t, applied_humi_high=:h, "
                        + "  applied_gas_high=:g, status='APPLIED', last_error=NULL, applied_at=NOW(3)",
                new MapSqlParameterSource().addValue("did", deviceId)
                        .addValue("t", temp).addValue("h", humi).addValue("g", gas));
    }
}
