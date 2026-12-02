package com.anjuhe.server.config;

import java.time.LocalDateTime;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * 演示环境种子数据：
 *   库里已有设备（db/anjuhe_schema.sql 初始化），但没有账号。
 *   这里建一个演示账号并绑定该设备为 GUARDIAN + owner，方便直接登录演示。
 *
 * 生产环境请把 app.demo.seed-enabled 置 false。
 */
@Component
public class DataSeeder implements ApplicationRunner {

    private static final Logger log = LoggerFactory.getLogger(DataSeeder.class);

    private final JdbcTemplate jdbc;
    private final boolean enabled;
    private final String demoDeviceId;

    public DataSeeder(JdbcTemplate jdbc,
                      @Value("${app.demo.seed-enabled:true}") boolean enabled,
                      @Value("${app.demo.device-id:demo_device_01}") String demoDeviceId) {
        this.jdbc = jdbc;
        this.enabled = enabled;
        this.demoDeviceId = demoDeviceId;
    }

    @Override
    public void run(ApplicationArguments args) {
        if (!enabled) {
            return;
        }
        Integer users = jdbc.queryForObject("SELECT COUNT(*) FROM app_user", Integer.class);
        if (users != null && users > 0) {
            return;
        }

        jdbc.update("INSERT INTO app_user (phone, nickname) VALUES (?, ?)", "13800138000", "演示家属");
        Long userId = jdbc.queryForObject("SELECT id FROM app_user WHERE phone = ?", Long.class, "13800138000");

        List<String> devices = jdbc.queryForList("SELECT device_id FROM device LIMIT 1", String.class);
        String deviceId = devices.isEmpty() ? null : devices.get(0);
        if (deviceId != null && userId != null) {
            Integer exists = jdbc.queryForObject(
                    "SELECT COUNT(*) FROM user_device_binding WHERE user_id = ? AND device_id = ?",
                    Integer.class, userId, deviceId);
            if (exists == null || exists == 0) {
                jdbc.update("INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state) "
                        + "VALUES (?, ?, 'GUARDIAN', 1, 'ACTIVE')", userId, deviceId);
            }
            jdbc.update("INSERT INTO home_status (device_id, level, reason, since, updated_at) "
                            + "VALUES (?, 0, 'ALL_CLEAR', NOW(3), NOW(3)) "
                            + "ON DUPLICATE KEY UPDATE updated_at = NOW(3)",
                    deviceId);
            jdbc.update("INSERT INTO device_shadow (device_id, online) VALUES (?, 0) "
                    + "ON DUPLICATE KEY UPDATE updated_at = updated_at", deviceId);
            // 学习期按 FR-6 居家档 7 天（原来是 14，与界面「第 N/7 天」对不上）。
            // warmup_start 取「今天」= 设备接入当天，之后 CareService 按它算 elapsedDays。
            jdbc.update("INSERT INTO baseline_state (device_id, phase, warmup_start, warmup_days) "
                    + "VALUES (?, 'WARMUP', CURDATE(), 7) ON DUPLICATE KEY UPDATE warmup_days = 7",
                    deviceId);
        }

        log.info("========================================================");
        log.info(" 演示账号已创建：13800138000（验证码固定 123456）");
        log.info(" 绑定设备：{}", deviceId == null ? demoDeviceId : deviceId);
        log.info("========================================================");
    }
}
