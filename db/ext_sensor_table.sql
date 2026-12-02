-- =====================================================================
-- 安居鹤 · 外部独立传感器（方案 4：不接线到开发板，自己联网上报）
--
-- 背景：板载传感器都长在那块 RK2206 上，在线状态只能"跟随终端"。
-- 如果家属另买了一个联网的人体传感器（卧室、卫生间），它有自己的网络和心跳，
-- 既不接板子、也不在 IoTDA 的物模型里，所以需要一条**独立的接入口**：
--
--   · 仍然挂在终端（device_id）下面 —— 一个家庭一个终端，传感器按房间分，
--     这样设备页、告警、上门排查仍然只有「一户人家」这一个视角；
--   · 但 source=EXT 的记录**在线判定看自己的 last_seen_at**，不看终端；
--   · 每条 EXT 传感器有自己的 ingest_token，设备端只带 token 就能上报，
--     不需要账号密码（也没有账号）。token 泄露只影响这一颗传感器的读数。
--
-- 与板载的区别（一张表说清）：
--   source=BOARD：读数来自 device_shadow，由 SensorService.syncFromShadow 写；
--   source=EXT  ：读数由 POST /api/ext/ingest 写，触发 NO_ACTIVITY 判定。
--
-- 用法：mysql -uroot -p --default-character-set=utf8mb4 anjuhe < ext_sensor_table.sql
-- 幂等：重复执行不会报错（列/索引都存在时跳过）。
-- =====================================================================

SET NAMES utf8mb4;
USE anjuhe;

-- MySQL 8 没有 ADD COLUMN IF NOT EXISTS，用 information_schema 判一下再动态执行
DROP PROCEDURE IF EXISTS anjuhe_add_col;
DROP PROCEDURE IF EXISTS anjuhe_add_idx;

DELIMITER $$

CREATE PROCEDURE anjuhe_add_col(IN tbl VARCHAR(64), IN col VARCHAR(64), IN ddl TEXT)
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.COLUMNS
                  WHERE TABLE_SCHEMA = 'anjuhe' AND TABLE_NAME = tbl AND COLUMN_NAME = col) THEN
    SET @s = CONCAT('ALTER TABLE `', tbl, '` ADD COLUMN ', ddl);
    PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;
  END IF;
END$$

CREATE PROCEDURE anjuhe_add_idx(IN tbl VARCHAR(64), IN idx VARCHAR(64), IN ddl TEXT)
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.STATISTICS
                  WHERE TABLE_SCHEMA = 'anjuhe' AND TABLE_NAME = tbl AND INDEX_NAME = idx) THEN
    SET @s = CONCAT('ALTER TABLE `', tbl, '` ADD ', ddl);
    PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;
  END IF;
END$$

DELIMITER ;

CALL anjuhe_add_col('device_sensor', 'source',
  "`source` VARCHAR(8) NOT NULL DEFAULT 'BOARD' COMMENT 'BOARD=板载(在线跟随终端) / EXT=外部独立传感器(自己上报)'");

CALL anjuhe_add_col('device_sensor', 'ingest_token',
  "`ingest_token` CHAR(32) NULL COMMENT '外部传感器上报令牌；仅 source=EXT 有值，唯一'");

CALL anjuhe_add_col('device_sensor', 'last_active_at',
  "`last_active_at` DATETIME(3) NULL COMMENT '最近一次「有人活动」的时刻(UTC)；仅 PRESENCE 用，NO_ACTIVITY 的计时起点'");

CALL anjuhe_add_idx('device_sensor', 'uk_ingest_token',
  'UNIQUE KEY `uk_ingest_token` (`ingest_token`)');

DROP PROCEDURE IF EXISTS anjuhe_add_col;
DROP PROCEDURE IF EXISTS anjuhe_add_idx;

-- 存量板载传感器的 source 补成 BOARD（DEFAULT 已经覆盖，这里只是把 NULL 兜一遍）
UPDATE device_sensor SET source = 'BOARD' WHERE source IS NULL OR source = '';

SELECT device_id, sensor_key, sensor_type, source,
       IF(ingest_token IS NULL, '-', CONCAT(LEFT(ingest_token, 6), '...')) AS token,
       last_reading, last_seen_at, last_active_at
FROM device_sensor ORDER BY device_id, id;
