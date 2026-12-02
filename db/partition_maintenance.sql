-- =====================================================================
-- 安居鹤 · 分区维护（sensor_sample 按月分区）
--
-- 用途：L1 原始采样只保留 30 天（FR-11.2）。
--   ① 每月补建未来 N 个月分区（默认 3），保证新数据不落进 p_future；
--   ② DROP 掉「分区上界早于 30 天前」的整分区 —— 比逐行 DELETE 快且不锁表。
--
-- 用法：
--   CALL sp_maintain_sensor_sample(3);
--   或开启事件调度自动跑：
--     SET GLOBAL event_scheduler = ON;
--     CREATE EVENT IF NOT EXISTS ev_partition_monthly
--       ON SCHEDULE EVERY 1 MONTH STARTS '2026-11-01 03:00:00'
--       DO CALL sp_maintain_sensor_sample(3);
-- =====================================================================

USE anjuhe;

DROP PROCEDURE IF EXISTS sp_maintain_sensor_sample;

DELIMITER $$

CREATE PROCEDURE sp_maintain_sensor_sample(IN p_months INT)
BEGIN
  DECLARE v_i      INT DEFAULT 0;
  DECLARE v_pname  VARCHAR(16);
  DECLARE v_less   VARCHAR(16);
  DECLARE v_month  DATE;

  -- ---------- ① 补建未来分区 ----------
  WHILE v_i < p_months DO
    SET v_month = DATE_ADD(DATE_FORMAT(CURDATE(), '%Y-%m-01'), INTERVAL v_i + 1 MONTH);
    SET v_pname = CONCAT('p', DATE_FORMAT(v_month, '%Y%m'));
    -- 分区 pYYYYMM 覆盖 [该月 1 日, 次月 1 日)，所以上界取「次月 1 日」
    SET v_less  = DATE_FORMAT(DATE_ADD(v_month, INTERVAL 1 MONTH), '%Y-%m-%d');

    IF NOT EXISTS (SELECT 1 FROM information_schema.partitions
                    WHERE table_schema = DATABASE()
                      AND table_name   = 'sensor_sample'
                      AND partition_name = v_pname) THEN
      SET @ddl = CONCAT('ALTER TABLE sensor_sample REORGANIZE PARTITION p_future INTO ('
                        'PARTITION ', v_pname, ' VALUES LESS THAN (TO_DAYS(''', v_less, ''')),'
                        'PARTITION p_future VALUES LESS THAN MAXVALUE)');
      PREPARE st FROM @ddl; EXECUTE st; DEALLOCATE PREPARE st;
    END IF;

    SET v_i = v_i + 1;
  END WHILE;

  -- ---------- ② 淘汰超期分区（保留 30 天） ----------
  BEGIN
    DECLARE done INT DEFAULT 0;
    DECLARE v_old VARCHAR(16);
    DECLARE cur CURSOR FOR
      SELECT partition_name
        FROM information_schema.partitions
       WHERE table_schema = DATABASE()
         AND table_name   = 'sensor_sample'
         AND partition_name <> 'p_future'
         AND partition_description <> 'MAXVALUE'
         AND CAST(partition_description AS UNSIGNED) <= TO_DAYS(CURDATE() - INTERVAL 30 DAY);
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = 1;

    OPEN cur;
    read_loop: LOOP
      FETCH cur INTO v_old;
      IF done = 1 THEN
        LEAVE read_loop;
      END IF;
      SET @ddl = CONCAT('ALTER TABLE sensor_sample DROP PARTITION ', v_old);
      PREPARE st FROM @ddl; EXECUTE st; DEALLOCATE PREPARE st;
    END LOOP;
    CLOSE cur;
  END;
END$$

DELIMITER ;
