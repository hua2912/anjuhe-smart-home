-- =====================================================================
-- 安居鹤 · 设备阈值（温度 / 湿度 / 可燃气）
--
-- 设计要点：
--   1. desired_* 是家属在 App 里设的「期望值」，applied_* 是设备回报的「实际生效值」。
--      两者必须分开存 —— 下发是异步的（设备可能离线、命令可能丢），
--      只存一个值就会出现「App 显示 40℃，板子还在按 35℃ 报警」。
--   2. 设备每次生效后主动回报（threshold_report），服务端据此更新 applied_*。
--      重启后设备回到编译期默认值，也会回报，App 立刻能看出差异。
--   3. 不存「低温阈值」：低温门限 0℃ 是安全底线，不开放给用户改。
--
-- 用法：mysql -uroot -p anjuhe < db/device_threshold_table.sql
-- =====================================================================

USE anjuhe;

CREATE TABLE IF NOT EXISTS device_threshold (
  device_id         VARCHAR(64)   NOT NULL COMMENT '设备 ID，一台设备一行',
  temp_high         DECIMAL(5,1)  NULL COMMENT '期望：温度上限 ℃',
  humi_high         DECIMAL(5,1)  NULL COMMENT '期望：湿度上限 %RH',
  gas_high          DECIMAL(7,1)  NULL COMMENT '期望：可燃气上限 ppm',

  applied_temp_high DECIMAL(5,1)  NULL COMMENT '设备回报的实际生效值',
  applied_humi_high DECIMAL(5,1)  NULL COMMENT '设备回报的湿度上限实际生效值；未回报过为空',
  applied_gas_high  DECIMAL(7,1)  NULL COMMENT '设备回报的可燃气上限实际生效值；未回报过为空',

  status            ENUM('PENDING','SENT','APPLIED','FAILED','QUEUED') NOT NULL DEFAULT 'PENDING'
                    COMMENT 'QUEUED=下发通道未配置，只存了期望值',
  last_error        VARCHAR(200)  NULL COMMENT '最近一次下发失败原因（设备离线 / 通道未配置 / 上报超时）',
  updated_by        BIGINT UNSIGNED NULL COMMENT '修改期望值的家属 user_id，便于追责',
  updated_at        DATETIME(3)   NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '期望值最近修改时刻',
  applied_at        DATETIME(3)   NULL COMMENT '设备最近一次回报生效值的时刻；与 updated_at 分开看才知道下发成没成',
  PRIMARY KEY (device_id)
) ENGINE=InnoDB COMMENT='温度/湿度/可燃气阈值：期望值与设备实际生效值分开存';
