-- =====================================================================
-- 安居鹤 · 数据权利工单表（导出 / 删除，FR-11.5）
--
-- 为什么单独给一份幂等脚本：
--   `data_request` 在主 schema 里就有，但有些环境是早期版本建的库，
--   升级时只补过 device_sensor，不一定有这张表。
--   导出/删除接口一旦遇到缺表会 500，现场排查成本很高，所以给一份可直接执行的补建脚本。
--
-- 用法：mysql -uroot -p anjuhe < db/data_request_table.sql
-- =====================================================================

USE anjuhe;

CREATE TABLE IF NOT EXISTS data_request (
  request_id  VARCHAR(24)  NOT NULL COMMENT 'exp_xxx / del_xxx，直接作为接口返回的 requestId',
  device_id   VARCHAR(64)  NOT NULL COMMENT '设备 ID',
  user_id     BIGINT UNSIGNED NULL COMMENT '发起人工单，必须是 owner',
  type        ENUM('EXPORT','DELETE') NOT NULL COMMENT 'EXPORT=导出 / DELETE=删除；两者都不删告警与安全日志',
  format      VARCHAR(8)   NULL COMMENT 'json / csv，仅 EXPORT',
  range_from  DATE         NULL COMMENT '数据范围起（含），空=不限',
  range_to    DATE         NULL COMMENT '数据范围止（含），空=不限',
  status      ENUM('PENDING','DONE','FAILED') NOT NULL DEFAULT 'PENDING' COMMENT 'PENDING 排队 / DONE 完成 / FAILED 失败',
  file_path   VARCHAR(255) NULL COMMENT '导出文件落地路径；DELETE 工单为空',
  error_msg   VARCHAR(200) NULL COMMENT '失败原因，给用户看的原文',
  created_at  DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '建单时刻',
  finished_at DATETIME(3)  NULL COMMENT '完成时刻；未完成时为空',
  PRIMARY KEY (request_id),
  KEY idx_device_created (device_id, created_at)
) ENGINE=InnoDB COMMENT='导出/删除工单：先落单再执行，保证可追溯';
