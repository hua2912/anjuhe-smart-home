-- =====================================================================
-- 安居鹤 · 传感器子设备（一个开发板 + 多个传感器）
--
-- 模型：device 这一行仍然是「终端 / 开发板」（deviceId 就是板子的 deviceId），
-- 板子下挂的传感器单独一张表，靠 sensor_key 固定标识。这样做的原因：
--   · 传感器没有独立联网能力（都接在板子上），给它们各自一个 deviceId 会与
--     平台的「一设备一证书」模型冲突；
--   · 但界面、告警、上门排查都需要「哪个传感器、装在哪、现在有没有数据」，
--     所以它们需要自己的档案，而不是只有 12 个属性名。
--
-- 这张表由服务端在收到**属性上报**时自动维护（见 SensorService.syncFromReport），
-- 不需要客户端插入；人只负责改名字/位置。
--
-- 用法：mysql -uroot -p --default-character-set=utf8mb4 anjuhe < sensor_table.sql
-- 幂等：重复执行不会报错。
-- =====================================================================

SET NAMES utf8mb4;
USE anjuhe;

CREATE TABLE IF NOT EXISTS device_sensor (
  id               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id        VARCHAR(64) NOT NULL COMMENT '所属终端（开发板）',
  sensor_key       VARCHAR(16) NOT NULL COMMENT 'temp_humi / gas / lux / presence / door / sos',
  sensor_type      VARCHAR(16) NOT NULL COMMENT 'TEMP_HUMI / GAS / LIGHT / PRESENCE / DOOR / FALL / BUTTON',
  display_name     VARCHAR(20) NOT NULL DEFAULT '' COMMENT '人起的名字，默认按类型给',
  install_location VARCHAR(20) NOT NULL DEFAULT '' COMMENT '安装位置，默认继承终端位置',
  last_reading     VARCHAR(32) NULL COMMENT '最近一次读数（展示用，字符串）',
  last_seen_at     DATETIME(3) NULL COMMENT '该传感器最近一次有数据的时刻（UTC）',
  created_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '首次发现该子设备的时刻',
  updated_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次随终端上报同步的时刻',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_sensor (device_id, sensor_key),
  CONSTRAINT fk_sensor_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='终端下的传感器子设备；在线跟随终端，不单独判定';

-- 存量设备补默认传感器档案（没有读数，等第一次上报就填上）
INSERT IGNORE INTO device_sensor (device_id, sensor_key, sensor_type, display_name, install_location)
SELECT d.device_id, s.k, s.t, s.n, d.install_location
FROM device d
JOIN (
  SELECT 'temp_humi' AS k, 'TEMP_HUMI' AS t, '温湿度' AS n UNION ALL
  SELECT 'gas',      'GAS',      '可燃气体'   UNION ALL
  SELECT 'lux',      'LIGHT',    '光照'       UNION ALL
  SELECT 'presence', 'PRESENCE', '人体感应'   UNION ALL
  SELECT 'door',     'DOOR',     '门磁'       UNION ALL
  SELECT 'sos',      'BUTTON',   '求助按钮'
) s
WHERE d.bind_state <> 'REMOVED';

SELECT device_id, sensor_key, display_name, install_location, last_reading, last_seen_at
FROM device_sensor ORDER BY device_id, id;
