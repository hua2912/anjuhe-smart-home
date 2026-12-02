-- =====================================================================
-- 安居鹤 · 多角色 / 多设备演示数据（幂等，可反复执行）
--
-- 目的：验证「一台板子多个人看、一个人多块板子看」这条主线。
--   · 13800138000  演示家属   → 所有设备：GUARDIAN（owner，唯一能 CLEAR / 邀请）
--   · 13800138001  王秀英     → 所有设备：GRID（只看跌倒 / 求助 / 烟雾燃气，只能 ACK）
--   · 13800138002  物业值班   → 所有设备：PROPERTY（只看烟雾燃气，只能 ACK）
--
-- 用法（客户端，注意加 --default-character-set=utf8mb4）：
--   mysql -uroot -p --default-character-set=utf8mb4 anjuhe < demo_multi_role.sql
--
-- 不做的事：
--   · 不建假设备。库里没有第二块板就不要硬编一条 —— 设备行必须由真实上报建立，
--     否则「在线台数」「最后上报」全是假的。第二块板接上后，重跑本脚本即可。
--   · 不改表结构，不动告警/处置历史。
-- =====================================================================

SET NAMES utf8mb4;
USE anjuhe;

-- ---------- 1. 账号（已存在就不动，避免覆盖现场改过的称呼） ----------
INSERT IGNORE INTO app_user (phone, nickname) VALUES ('13800138001', '王秀英');
INSERT IGNORE INTO app_user (phone, nickname) VALUES ('13800138002', '物业值班');
-- 演示家属账号由服务端 DataSeeder 建；这里兜底一次，便于清库后直接跑脚本
INSERT IGNORE INTO app_user (phone, nickname) VALUES ('13800138000', '演示家属');

-- ---------- 2. 绑定：用「人 × 设备 × 角色」笛卡尔积补齐 ----------
-- 一条 SQL 覆盖所有设备，新板子接进 device 表后重跑就会自动补上；
-- ON DUPLICATE KEY 只会把已解绑的历史行重新激活，不会产生重复关系
-- （唯一键是 uk_user_device_role (user_id, device_id, role)）。

INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state, unbound_at)
SELECT u.id, d.device_id, 'GUARDIAN', 1, 'ACTIVE', NULL
FROM app_user u
JOIN device d ON d.bind_state <> 'REMOVED'
WHERE u.phone = '13800138000'
ON DUPLICATE KEY UPDATE is_owner = 1, state = 'ACTIVE', unbound_at = NULL;

INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state, unbound_at)
SELECT u.id, d.device_id, 'GRID', 0, 'ACTIVE', NULL
FROM app_user u
JOIN device d ON d.bind_state <> 'REMOVED'
WHERE u.phone = '13800138001'
ON DUPLICATE KEY UPDATE is_owner = 0, state = 'ACTIVE', unbound_at = NULL;

INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state, unbound_at)
SELECT u.id, d.device_id, 'PROPERTY', 0, 'ACTIVE', NULL
FROM app_user u
JOIN device d ON d.bind_state <> 'REMOVED'
WHERE u.phone = '13800138002'
ON DUPLICATE KEY UPDATE is_owner = 0, state = 'ACTIVE', unbound_at = NULL;

-- 设备可能停在 PENDING_REPORT（家属自行添加、还没上报过），有绑定就算 BOUND
UPDATE device d
SET d.bind_state = 'BOUND', d.bound_at = IFNULL(d.bound_at, NOW(3))
WHERE d.bind_state = 'PENDING_REPORT'
  AND EXISTS (SELECT 1 FROM user_device_binding b
              WHERE b.device_id = d.device_id AND b.state = 'ACTIVE' AND b.unbound_at IS NULL);

-- ---------- 3. 核对 ----------
SELECT u.phone, u.nickname, b.role, b.is_owner, b.state, b.device_id
FROM user_device_binding b
JOIN app_user u ON u.id = b.user_id
WHERE b.unbound_at IS NULL
ORDER BY u.phone, b.device_id, b.role;

-- 期望：演示家属每台设备 1 行 GUARDIAN(owner=1)；网格员/物业每台 1 行且 owner=0
SELECT device_id, COUNT(*) AS members FROM user_device_binding
WHERE unbound_at IS NULL AND state = 'ACTIVE' GROUP BY device_id;
