-- =====================================================================
-- 安居鹤 · 北向数据库 DDL（MySQL 8.0）
-- 依据：《实现计划-北向.md》第五节 5.1~5.10
-- 表数：21 张核心 + 2 张可选
-- 约定：
--   · 全库 UTF-8（utf8mb4），时间统一存 UTC（DATETIME(3)，毫秒精度）
--   · stat_date 是本地日期（Asia/Shanghai）按日切分，不是 UTC 日期
--   · 审计表 authz_audit、合规表 consent_record / data_request 故意不建外键，
--     避免删设备时连带丢失合规凭证
--   · 分区表 sensor_sample 不能建外键（MySQL 限制），改由应用保证引用完整性
-- =====================================================================

SET NAMES utf8mb4;
SET FOREIGN_KEY_CHECKS = 0;

DROP DATABASE IF EXISTS anjuhe;
CREATE DATABASE anjuhe DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE anjuhe;

-- ---------------------------------------------------------------------
-- 1. 账号与授权
-- ---------------------------------------------------------------------

CREATE TABLE app_user (
  id            BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  phone         VARCHAR(11)  NOT NULL                  COMMENT '手机号，11 位',
  nickname      VARCHAR(32)  NOT NULL DEFAULT ''       COMMENT '称呼，注册时唯一多采集的字段',
  status        ENUM('ACTIVE','DISABLED') NOT NULL DEFAULT 'ACTIVE' COMMENT '账号状态',
  created_at    DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '注册时间',
  last_login_at DATETIME(3)  NULL COMMENT '最近一次登录时间，登录接口每次刷新',
  PRIMARY KEY (id),
  UNIQUE KEY uk_phone (phone)
) ENGINE=InnoDB COMMENT='App 账号：手机号 + 验证码登录，故意不存密码';

CREATE TABLE sms_code (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  phone      VARCHAR(11) NOT NULL COMMENT '接收验证码的手机号',
  code       CHAR(6)     NOT NULL COMMENT '6 位数字验证码',
  expire_at  DATETIME(3) NOT NULL COMMENT '5 分钟有效',
  used       TINYINT(1)  NOT NULL DEFAULT 0 COMMENT '1=已使用；防止同一条码被重复提交',
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '发送时刻，过期判断基准',
  PRIMARY KEY (id),
  KEY idx_phone_expire (phone, expire_at)
) ENGINE=InnoDB COMMENT='【可选】验证码；生产环境换 Redis';

CREATE TABLE device (
  id               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id        VARCHAR(64) NOT NULL COMMENT '华为云 IoTDA 的 device_id',
  display_name     VARCHAR(20) NOT NULL DEFAULT '' COMMENT '家属起的名字，如 爸妈家',
  install_location VARCHAR(20) NOT NULL DEFAULT '' COMMENT '安装位置',
  elder_name       VARCHAR(20) NOT NULL DEFAULT '' COMMENT '老人称呼；App 里所有姓名显示都读它，不许客户端写死',
  elder_address    VARCHAR(60) NOT NULL DEFAULT '' COMMENT '老人住址；生产应移到 elder_profile 加密存储',
  elder_phone      VARCHAR(20) NOT NULL DEFAULT '' COMMENT '老人联系电话；只对家属下发（网格员/物业被裁剪）',
  product_id       VARCHAR(64) NULL COMMENT 'IoTDA product_id',
  firmware_ver     VARCHAR(32) NULL COMMENT '固件版本，设备上报属性时顺带写入',
  bind_state       ENUM('PENDING_REPORT','BOUND','REMOVED') NOT NULL DEFAULT 'PENDING_REPORT'
                   COMMENT 'PENDING_REPORT=家属自行添加等待首次上报；REMOVED=逻辑删除',
  bind_code        VARCHAR(32) NULL COMMENT '一次性绑定码（FR-9 碰一碰），演示可空',
  bound_at         DATETIME(3) NULL COMMENT '首次绑定时刻；解绑再绑不覆盖',
  created_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '档案创建时刻',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_id (device_id),
  KEY idx_bind_state (bind_state)
) ENGINE=InnoDB COMMENT='设备档案；删除一律置 REMOVED，不物理删';

CREATE TABLE elder_profile (
  device_id              VARCHAR(64)   NOT NULL COMMENT '设备 ID，一台设备一条；解绑即删本行',
  name_enc               VARBINARY(512) NULL COMMENT '姓名密文（AES-GCM，密钥走环境变量）',
  address_enc            VARBINARY(512) NULL COMMENT '住址密文',
  phone_enc              VARBINARY(512) NULL COMMENT '联系电话密文',
  emergency_contact_enc  VARBINARY(512) NULL COMMENT '紧急联系人密文',
  created_at             DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '建档时刻',
  PRIMARY KEY (device_id),
  CONSTRAINT fk_elder_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='L4 老人身份信息：字段级加密，解绑即删本行';

CREATE TABLE user_device_binding (
  id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  user_id     BIGINT UNSIGNED NOT NULL COMMENT '账号 ID，对应 app_user.id',
  device_id   VARCHAR(64) NOT NULL COMMENT '设备 ID；所有可见范围都由这张表决定',
  role        ENUM('ELDER','GUARDIAN','GRID','PROPERTY') NOT NULL COMMENT '角色是人与设备的关系',
  is_owner    TINYINT(1) NOT NULL DEFAULT 0 COMMENT '仅 owner 能移除设备/删除数据',
  state       ENUM('PENDING_ACCEPT','ACTIVE','UNBOUND') NOT NULL DEFAULT 'ACTIVE' COMMENT '邀请待接受 / 生效 / 已解绑',
  bound_at    DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '绑定生效时刻；重新邀请接受后会刷新',
  unbound_at  DATETIME(3) NULL COMMENT '解绑留痕，L4 数据 30 天后由定时任务清理',
  PRIMARY KEY (id),
  UNIQUE KEY uk_user_device_role (user_id, device_id, role),
  KEY idx_device_role (device_id, role),
  CONSTRAINT fk_bind_user   FOREIGN KEY (user_id)   REFERENCES app_user (id) ON DELETE CASCADE,
  CONSTRAINT fk_bind_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='账号 ≠ 权限：能看什么由本表角色决定，JWT 里不放角色';

-- 终端（开发板）下挂的传感器子设备：一块板 + 多个传感器
-- 由服务端在收到属性上报时自动维护（SensorService.syncFromShadow），客户端不插入
CREATE TABLE device_sensor (
  id               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id        VARCHAR(64) NOT NULL COMMENT '所属终端（开发板）',
  sensor_key       VARCHAR(16) NOT NULL COMMENT 'temp_humi / gas / lux / presence / door / fall / sos',
  sensor_type      VARCHAR(16) NOT NULL COMMENT 'TEMP_HUMI / GAS / LIGHT / PRESENCE / DOOR / BUTTON',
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

CREATE TABLE user_push_token (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  user_id    BIGINT UNSIGNED NOT NULL COMMENT '账号 ID；一人多端就是本表多行',
  channel    ENUM('PUSH') NOT NULL DEFAULT 'PUSH' COMMENT '推送通道，当前仅 PUSH（鸿蒙系统通知）',
  platform   VARCHAR(16) NULL COMMENT 'harmonyos / android / ios',
  token      VARCHAR(128) NOT NULL COMMENT '厂商推送 token，客户端启动时上报',
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近刷新时刻，token 变更即覆盖',
  PRIMARY KEY (id),
  UNIQUE KEY uk_user_token (user_id, token),
  CONSTRAINT fk_push_user FOREIGN KEY (user_id) REFERENCES app_user (id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='推送 token，一人多端';

CREATE TABLE authz_audit (
  id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  actor_user_id  BIGINT UNSIGNED NULL COMMENT '操作者；token 无效或匿名时为空',
  role           VARCHAR(16)  NULL COMMENT '操作者当时在该设备上的角色快照',
  method         VARCHAR(8)   NULL COMMENT 'HTTP 方法',
  api            VARCHAR(128) NULL COMMENT '请求路径，不含 query（避免把 token 写进审计）',
  target_device  VARCHAR(64)  NULL COMMENT '被访问的设备 ID',
  result         ENUM('ALLOW','DENY') NOT NULL DEFAULT 'ALLOW' COMMENT 'ALLOW=通过；DENY=越权被拒，重点看它',
  ip             VARCHAR(45)  NULL COMMENT '来源 IP，45 位兼容 IPv6',
  ts             DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '记录时刻（UTC）',
  PRIMARY KEY (id),
  KEY idx_target_ts (target_device, ts),
  KEY idx_actor_ts (actor_user_id, ts)
) ENGINE=InnoDB COMMENT='越权与敏感操作审计（FR-11.4）；故意不建外键';

-- ---------------------------------------------------------------------
-- 2. 设备状态
-- ---------------------------------------------------------------------

CREATE TABLE device_shadow (
  device_id    VARCHAR(64) NOT NULL COMMENT '设备 ID，一台设备一行快照',
  temperature  DECIMAL(5,2)  NULL COMMENT '℃',
  humidity     DECIMAL(5,2)  NULL COMMENT '%',
  illumination DECIMAL(8,1)  NULL COMMENT 'lx',
  gas          DECIMAL(8,2)  NULL COMMENT 'ppm',
  presence     VARCHAR(4)    NULL COMMENT 'ON/OFF 人体红外（OFF 有 3 字符，不能给 2）',
  accel_x      DECIMAL(6,3)  NULL COMMENT 'g',
  accel_y      DECIMAL(6,3)  NULL COMMENT '加速度 Y 轴，单位 g',
  accel_z      DECIMAL(6,3)  NULL COMMENT '加速度 Z 轴，单位 g',
  accel_mag    DECIMAL(6,3)  NULL COMMENT '三轴合模值 g',
  fall_status  VARCHAR(4)    NULL COMMENT 'ON/OFF',
  k3_status    VARCHAR(4)    NULL COMMENT 'ON/OFF，K3 开关当前状态',
  door_status  VARCHAR(4)    NULL COMMENT 'ON=门开 / OFF=门关（门磁 PB0）',
  online       TINYINT(1) NOT NULL DEFAULT 0 COMMENT '1=在线；必须配合 updated_at 判断，单独读会误判（断电不会改成 0）',
  rssi         SMALLINT NULL COMMENT 'WiFi 信号强度 dBm',
  updated_at   DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次上报时刻；离线检测写 online=0 时必须保持本列不变',
  PRIMARY KEY (device_id),
  CONSTRAINT fk_shadow_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='最新状态快照；12 个传感器列 = 固件上报的 12 个属性';

CREATE TABLE home_status (
  device_id  VARCHAR(64) NOT NULL COMMENT '设备 ID，一台设备一行',
  level      TINYINT NOT NULL DEFAULT 0 COMMENT '0 安全 / 1 注意 / 2 紧急 / 3 监测受限',
  reason     VARCHAR(64) NOT NULL DEFAULT 'ALL_CLEAR' COMMENT '等级原因码：ALL_CLEAR / FALL_ALERTING / DEVICE_OFFLINE 等',
  since      DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '进入当前等级的时刻',
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次重算时刻',
  PRIMARY KEY (device_id),
  CONSTRAINT fk_home_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE,
  CONSTRAINT ck_home_level CHECK (level BETWEEN 0 AND 3)
) ENGINE=InnoDB COMMENT='家的安全等级（§8.2）；与单条告警状态两套独立，不可聚合推导';

CREATE TABLE connectivity_event (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id    VARCHAR(64) NOT NULL COMMENT '设备 ID',
  online_at    DATETIME(3) NOT NULL COMMENT '本段在线区间起点；一行代表一段在线，不是一次事件',
  offline_at   DATETIME(3) NULL COMMENT 'NULL = 仍在线',
  duration_sec INT NULL COMMENT '本段在线时长；为 NULL 表示区间尚未闭合',
  PRIMARY KEY (id),
  KEY idx_device_online (device_id, online_at),
  CONSTRAINT fk_conn_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='上下线区间；简报的 offline_minutes 由它计算';

-- ---------------------------------------------------------------------
-- 3. 采集流水（L1，30 天）
-- ---------------------------------------------------------------------

CREATE TABLE sensor_sample (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键，与 sampled_at 组成复合主键（分区键必须进主键）',
  device_id  VARCHAR(64)   NOT NULL COMMENT '设备 ID',
  metric     VARCHAR(16)   NOT NULL COMMENT 'temperature/humidity/illumination/gas/accel_mag',
  value      DECIMAL(10,3) NOT NULL COMMENT '读数，单位随 metric 变化（℃ / % / lx / ppm / g）',
  sampled_at DATETIME(3)   NOT NULL COMMENT '采样时刻，按月 RANGE 分区键',
  PRIMARY KEY (id, sampled_at),          -- 分区表：分区键必须进主键
  KEY idx_dev_metric_time (device_id, metric, sampled_at)
) ENGINE=InnoDB COMMENT='L1 原始采样，30 天；按月分区，过期整分区 DROP'
PARTITION BY RANGE (TO_DAYS(sampled_at)) (
  PARTITION p202610 VALUES LESS THAN (TO_DAYS('2026-11-01')),
  PARTITION p202611 VALUES LESS THAN (TO_DAYS('2026-12-01')),
  PARTITION p202612 VALUES LESS THAN (TO_DAYS('2027-01-01')),
  PARTITION p202701 VALUES LESS THAN (TO_DAYS('2027-02-01')),
  PARTITION p_future VALUES LESS THAN MAXVALUE
);

CREATE TABLE fall_sample (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id  VARCHAR(64) NOT NULL COMMENT '设备 ID',
  acc_x      DECIMAL(6,3) NULL COMMENT '加速度 X 轴，单位 g',
  acc_y      DECIMAL(6,3) NULL COMMENT '加速度 Y 轴，单位 g',
  acc_z      DECIMAL(6,3) NULL COMMENT '加速度 Z 轴，单位 g',
  gyro_x     DECIMAL(8,2) NULL COMMENT '°/s',
  gyro_y     DECIMAL(8,2) NULL COMMENT '角速度 Y 轴，单位 °/s',
  gyro_z     DECIMAL(8,2) NULL COMMENT '角速度 Z 轴，单位 °/s',
  magnitude  DECIMAL(6,3) NULL COMMENT '三轴合模值，单位 g；失重 <0.5、撞击 >2.0 是跌倒判据',
  phase      ENUM('FREEFALL','IMPACT','SETTLE','STILL') NULL COMMENT '跌倒三阶段',
  sampled_at DATETIME(3) NOT NULL COMMENT '采样时刻',
  PRIMARY KEY (id),
  KEY idx_device_time (device_id, sampled_at)
) ENGINE=InnoDB COMMENT='L1 姿态采样，只写异常时段（正常时段不落库）';

-- ---------------------------------------------------------------------
-- 4. 告警与闭环
-- ---------------------------------------------------------------------

CREATE TABLE alert_event (
  id            BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id     VARCHAR(64) NOT NULL COMMENT '设备 ID',
  seq           INT UNSIGNED NOT NULL COMMENT '设备端单调递增序号，补报去重靠它',
  alert_type    ENUM('FALL','SOS','GAS_SMOKE','NO_ACTIVITY','ENV_ABNORMAL','DEVICE_OFFLINE','BASELINE_DRIFT') NOT NULL COMMENT 'FALL 跌倒 / SOS 按键 / GAS_SMOKE 燃气 / NO_ACTIVITY 无活动 / ENV_ABNORMAL 环境越限 / DEVICE_OFFLINE 掉线 / BASELINE_DRIFT 基线偏离',
  level         TINYINT NOT NULL DEFAULT 1 COMMENT '1~3',
  state         ENUM('PENDING','ALERTING','ACKED','CLEARED') NOT NULL DEFAULT 'ALERTING'
                COMMENT 'NORMAL 不落库：没有行就是没有告警',
  source        ENUM('DEVICE','SERVER') NOT NULL DEFAULT 'DEVICE'
                COMMENT '固件只上行 fall/k3/env，其余三类由服务端派生',
  evidence      JSON NULL COMMENT '判定依据快照（阶段、读数、阈值）',
  triggered_at  DATETIME(3) NOT NULL COMMENT '事件真实发生时间（补报时来自 eventTime）',
  received_at   DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '服务端入库时间，增量游标用它',
  delivered_late TINYINT(1) GENERATED ALWAYS AS (
                  IF(TIMESTAMPDIFF(SECOND, triggered_at, received_at) > 30, 1, 0)
                ) STORED COMMENT '补报标记：入库晚于发生 30 秒以上',
  duration_sec  INT NULL COMMENT 'ON→OFF 配对后的持续时长',
  device_cleared_at DATETIME(3) NULL
                COMMENT '设备端解除时刻（老人按 K3 取消/读数回落）。只表示现场不再危险，不代表已处置：state 仍留 ALERTING，等家属填处置结果才 CLEARED',
  closed_at     DATETIME(3) NULL COMMENT 'CLEAR 时间',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_seq (device_id, seq),
  KEY idx_device_triggered (device_id, triggered_at),
  KEY idx_state (state),
  KEY idx_received (received_at),
  CONSTRAINT fk_alert_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE,
  CONSTRAINT ck_alert_level CHECK (level BETWEEN 1 AND 3)
) ENGINE=InnoDB COMMENT='L2 预警事件；UNIQUE(device_id,seq) 保证补报幂等';

CREATE TABLE alert_ack (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  event_id   BIGINT UNSIGNED NOT NULL COMMENT '对应 alert_event.id',
  action     ENUM('ACK','CLEAR') NOT NULL COMMENT 'ACK=我这就联系；CLEAR=填写处置结果，两者永不同屏',
  user_id    BIGINT UNSIGNED NULL COMMENT '处置人；设备现场解除由他人代填时可为空',
  role       VARCHAR(16) NULL COMMENT '处置人当时的角色快照，后续换绑不影响历史',
  result     VARCHAR(32) NULL COMMENT 'CLEAR 必填：FALSE_ALARM/HANDLED_ON_SITE/HANDLED_REMOTE/NO_ONE_HOME/OTHER',
  remark     VARCHAR(200) NULL COMMENT '备注；CLEAR 时可写处置经过',
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '处置时刻（UTC）',
  PRIMARY KEY (id),
  KEY idx_event (event_id),
  CONSTRAINT fk_ack_event FOREIGN KEY (event_id) REFERENCES alert_event (id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='处置记录；更正处置结果=追加一行，不覆盖历史';

CREATE TABLE notification_log (
  id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  event_id    BIGINT UNSIGNED NULL COMMENT '对应告警；简报、上下线等非告警推送为空',
  user_id     BIGINT UNSIGNED NULL COMMENT '接收人；一人多端就是多行',
  channel     ENUM('WS','PUSH','SMS') NOT NULL COMMENT 'WS 长连接 / PUSH 系统通知 / SMS 短信（未实现）',
  status      ENUM('SENT','FAILED','READ') NOT NULL DEFAULT 'SENT' COMMENT 'SENT 已发出 / FAILED 失败 / READ 已读',
  sent_at     DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '发出时刻',
  read_at     DATETIME(3) NULL COMMENT '客户端读取时刻；用于统计“多久才看到告警”',
  retry_count TINYINT NOT NULL DEFAULT 0 COMMENT '已重试次数；超过上限即判 FAILED',
  PRIMARY KEY (id),
  KEY idx_event (event_id),
  KEY idx_user_sent (user_id, sent_at)
) ENGINE=InnoDB COMMENT='推送与送达状态（FR-7.4 多终端）';

CREATE TABLE safety_log (
  id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id  VARCHAR(64) NOT NULL COMMENT '设备 ID',
  event_id   BIGINT UNSIGNED NULL COMMENT '来源告警；手工补录时可为空',
  alert_type VARCHAR(24) NULL COMMENT '告警类型快照，告警表枚举调整不影响历史日志',
  summary    VARCHAR(200) NOT NULL COMMENT '一句话结论，供长期跟踪翻看',
  closed_at  DATETIME(3) NOT NULL COMMENT '闭环时刻',
  PRIMARY KEY (id),
  KEY idx_device_closed (device_id, closed_at)
) ENGINE=InnoDB COMMENT='居家安全日志：闭环后归档，长期跟踪';

-- ---------------------------------------------------------------------
-- 5. 照护内容（L3）
-- ---------------------------------------------------------------------

CREATE TABLE activity_daily (
  id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id      VARCHAR(64) NOT NULL COMMENT '设备 ID',
  stat_date      DATE NOT NULL COMMENT '本地日期（Asia/Shanghai）',
  activity_count INT NOT NULL DEFAULT 0 COMMENT '当日活动次数；PIR 由无人变有人记 1 次，不是采样点数（否则放大 6 倍）',
  hour_dist      JSON NULL COMMENT '24 维数组',
  first_active   TIME NULL COMMENT '当日首次活动时刻（本地时间）',
  last_active    TIME NULL COMMENT '当日末次活动时刻（本地时间）',
  night_wakeups  INT NOT NULL DEFAULT 0 COMMENT '夜间起身次数，22:00~06:00',
  mom_change     DECIMAL(6,4) NULL COMMENT '对昨日环比，NULL=昨日无数据',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_date (device_id, stat_date)
) ENGINE=InnoDB COMMENT='每日活动统计';

CREATE TABLE activity_baseline (
  id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id      VARCHAR(64) NOT NULL COMMENT '设备 ID',
  stat_date      DATE NOT NULL COMMENT '统计日期（Asia/Shanghai），与 activity_daily 同日对齐',
  hour_dist      JSON NULL COMMENT '24 维小时活动分布（JSON 数组），用于比对作息偏移',
  first_active   TIME NULL COMMENT '当日首次活动时刻',
  last_active    TIME NULL COMMENT '当日末次活动时刻',
  activity_total INT NOT NULL DEFAULT 0 COMMENT '当日活动总次数',
  night_wakeups  INT NOT NULL DEFAULT 0 COMMENT '夜间起身次数，22:00~06:00',
  phase          ENUM('WARMUP','ADAPTIVE') NOT NULL DEFAULT 'WARMUP' COMMENT 'WARMUP=学习期只记不判；ADAPTIVE=自适应期参与偏离判定',
  delta_pct      DECIMAL(6,4) NULL COMMENT '与历史累计的偏离',
  updated_at     DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次重算时刻',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_date (device_id, stat_date)
) ENGINE=InnoDB COMMENT='基线学习中间结果（FR-6）';

CREATE TABLE baseline_state (
  device_id      VARCHAR(64) NOT NULL COMMENT '设备 ID，一台设备一行',
  phase          ENUM('WARMUP','ADAPTIVE') NOT NULL DEFAULT 'WARMUP' COMMENT 'WARMUP=学习期（7~14 天）；ADAPTIVE=已进入自适应期',
  warmup_start   DATE NULL COMMENT '学习期首日，取首个有活动数据的日期；显示“第 N 天”以它为准',
  warmup_days    TINYINT NOT NULL DEFAULT 14 COMMENT '学习期天数，默认 14；改它只影响展示，不改历史数据',
  baseline_value DECIMAL(8,2) NULL COMMENT '当前基线（活动次数）',
  drift_flag     TINYINT(1) NOT NULL DEFAULT 0 COMMENT '7 日均值较历史累计跌 25% 置 1',
  last_update_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次基线更新时刻',
  PRIMARY KEY (device_id),
  CONSTRAINT fk_baseline_device FOREIGN KEY (device_id) REFERENCES device (device_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='基线状态机，单行/设备；只读接口，无切换开关（§8.8）';

CREATE TABLE daily_briefing (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id    VARCHAR(64) NOT NULL COMMENT '设备 ID',
  stat_date    DATE NOT NULL COMMENT '简报覆盖的本地日期（Asia/Shanghai）',
  source       ENUM('llm','template','insufficient') NOT NULL COMMENT 'llm=模型生成 / template=模板兜底 / insufficient=数据不足，App 按它显示徽标',
  metrics      JSON NOT NULL COMMENT '结构化统计，始终有值',
  text         TEXT NULL COMMENT '自然语言正文 150~300 字',
  generated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '生成时刻；重跑覆盖为最新一次',
  PRIMARY KEY (id),
  UNIQUE KEY uk_device_date (device_id, stat_date)
) ENGINE=InnoDB COMMENT='AI 每日照护简报（FR-10）；template=离线兜底';

-- ---------------------------------------------------------------------
-- 6. 隐私合规（FR-11.5）；故意不建外键
-- ---------------------------------------------------------------------

CREATE TABLE consent_record (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
  device_id    VARCHAR(64) NOT NULL COMMENT '设备 ID',
  subject      ENUM('ELDER','GUARDIAN') NOT NULL COMMENT '老人是第一同意主体',
  user_id      BIGINT UNSIGNED NULL COMMENT 'ELDER 现场确认时可为空',
  action       ENUM('GRANT','WITHDRAW') NOT NULL COMMENT 'GRANT=授权 / WITHDRAW=撤回；撤回是新增一行，不改旧行',
  method       ENUM('APP','FIELD') NOT NULL COMMENT 'FIELD=现场确认',
  confirmed_by BIGINT UNSIGNED NULL COMMENT '代为确认的监护人 user_id；老人现场确认时与 user_id 二选一',
  created_at   DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '记录时刻；合规凭证，任何情况下不得更新或删除',
  PRIMARY KEY (id),
  KEY idx_device_subject_time (device_id, subject, created_at)
) ENGINE=InnoDB COMMENT='同意与撤回；撤回=新增 WITHDRAW 行，不改旧行（合规凭证不可篡改）';

CREATE TABLE data_request (
  request_id  VARCHAR(24) NOT NULL COMMENT 'exp_xxx / del_xxx，直接作为接口返回的 requestId',
  device_id   VARCHAR(64) NOT NULL COMMENT '设备 ID',
  user_id     BIGINT UNSIGNED NULL COMMENT '发起人工单，必须是 owner',
  type        ENUM('EXPORT','DELETE') NOT NULL COMMENT 'EXPORT=导出 / DELETE=删除；两者都不删告警与安全日志',
  format      VARCHAR(8) NULL COMMENT 'json / csv，仅 EXPORT',
  range_from  DATE NULL COMMENT '数据范围起（含），空=不限',
  range_to    DATE NULL COMMENT '数据范围止（含），空=不限',
  status      ENUM('PENDING','DONE','FAILED') NOT NULL DEFAULT 'PENDING' COMMENT 'PENDING 排队 / DONE 完成 / FAILED 失败',
  file_path   VARCHAR(255) NULL COMMENT '导出文件落地路径；DELETE 工单为空',
  error_msg   VARCHAR(200) NULL COMMENT '失败原因，给用户看的原文',
  created_at  DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '建单时刻',
  finished_at DATETIME(3) NULL COMMENT '完成时刻；未完成时为空',
  PRIMARY KEY (request_id),
  KEY idx_device_created (device_id, created_at)
) ENGINE=InnoDB COMMENT='导出/删除工单：先落单再执行，保证可追溯';

CREATE TABLE threshold_config (
  device_id  VARCHAR(64) NOT NULL COMMENT '设备 ID',
  metric     VARCHAR(16) NOT NULL COMMENT '指标名：temperature / humidity / gas',
  warn_value DECIMAL(10,3) NULL COMMENT '预警阈值，达到即提示',
  crit_value DECIMAL(10,3) NULL COMMENT '紧急阈值，达到即按高等级告警处置',
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近更新时刻',
  PRIMARY KEY (device_id, metric)
) ENGINE=InnoDB COMMENT='【可选】阈值记录，仅用于与固件 anjuhe.alert.* 对齐留痕，不提供修改接口';

SET FOREIGN_KEY_CHECKS = 1;

-- ---------------------------------------------------------------------
-- 初始化：一台演示设备（对应固件出厂默认身份）
-- ---------------------------------------------------------------------

INSERT INTO device (device_id, display_name, install_location, bind_state, bound_at)
VALUES ('demo_device_01', '爸妈家', '客厅电视柜', 'BOUND', NOW(3));

INSERT INTO device_shadow (device_id, online) VALUES ('demo_device_01', 0);
INSERT INTO home_status (device_id, level, reason) VALUES ('demo_device_01', 0, 'ALL_CLEAR');
INSERT INTO baseline_state (device_id, phase) VALUES ('demo_device_01', 'WARMUP');
