-- 由 add_comments.py 生成：给所有表补齐字段备注
SET NAMES utf8mb4;
ALTER TABLE `activity_baseline`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `stat_date` date NOT NULL COMMENT '统计日期（Asia/Shanghai），与 activity_daily 同日对齐',
  MODIFY COLUMN `hour_dist` json NULL COMMENT '24 维小时活动分布（JSON 数组），用于比对作息偏移',
  MODIFY COLUMN `first_active` time NULL COMMENT '当日首次活动时刻',
  MODIFY COLUMN `last_active` time NULL COMMENT '当日末次活动时刻',
  MODIFY COLUMN `activity_total` int NOT NULL DEFAULT 0 COMMENT '当日活动总次数',
  MODIFY COLUMN `night_wakeups` int NOT NULL DEFAULT 0 COMMENT '夜间起身次数，22:00~06:00',
  MODIFY COLUMN `phase` enum('WARMUP','ADAPTIVE') NOT NULL DEFAULT 'WARMUP' COMMENT 'WARMUP=学习期只记不判；ADAPTIVE=自适应期参与偏离判定',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次重算时刻';
ALTER TABLE `activity_daily`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `activity_count` int NOT NULL DEFAULT 0 COMMENT '当日活动次数；PIR 由无人变有人记 1 次，不是采样点数（否则放大 6 倍）',
  MODIFY COLUMN `first_active` time NULL COMMENT '当日首次活动时刻（本地时间）',
  MODIFY COLUMN `last_active` time NULL COMMENT '当日末次活动时刻（本地时间）',
  MODIFY COLUMN `night_wakeups` int NOT NULL DEFAULT 0 COMMENT '夜间起身次数，22:00~06:00';
ALTER TABLE `alert_ack`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `event_id` bigint unsigned NOT NULL COMMENT '对应 alert_event.id',
  MODIFY COLUMN `user_id` bigint unsigned NULL COMMENT '处置人；设备现场解除由他人代填时可为空',
  MODIFY COLUMN `role` varchar(16) NULL COMMENT '处置人当时的角色快照，后续换绑不影响历史',
  MODIFY COLUMN `remark` varchar(200) NULL COMMENT '备注；CLEAR 时可写处置经过',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '处置时刻（UTC）';
ALTER TABLE `alert_event`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `alert_type` enum('FALL','SOS','GAS_SMOKE','NO_ACTIVITY','ENV_ABNORMAL','DEVICE_OFFLINE','BASELINE_DRIFT') NOT NULL COMMENT 'FALL 跌倒 / SOS 按键 / GAS_SMOKE 燃气 / NO_ACTIVITY 无活动 / ENV_ABNORMAL 环境越限 / DEVICE_OFFLINE 掉线 / BASELINE_DRIFT 基线偏离';
ALTER TABLE `app_user`
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '注册时间',
  MODIFY COLUMN `last_login_at` datetime(3) NULL COMMENT '最近一次登录时间，登录接口每次刷新';
ALTER TABLE `authz_audit`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `actor_user_id` bigint unsigned NULL COMMENT '操作者；token 无效或匿名时为空',
  MODIFY COLUMN `role` varchar(16) NULL COMMENT '操作者当时在该设备上的角色快照',
  MODIFY COLUMN `method` varchar(8) NULL COMMENT 'HTTP 方法',
  MODIFY COLUMN `api` varchar(128) NULL COMMENT '请求路径，不含 query（避免把 token 写进审计）',
  MODIFY COLUMN `target_device` varchar(64) NULL COMMENT '被访问的设备 ID',
  MODIFY COLUMN `result` enum('ALLOW','DENY') NOT NULL DEFAULT 'ALLOW' COMMENT 'ALLOW=通过；DENY=越权被拒，重点看它',
  MODIFY COLUMN `ip` varchar(45) NULL COMMENT '来源 IP，45 位兼容 IPv6',
  MODIFY COLUMN `ts` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '记录时刻（UTC）';
ALTER TABLE `baseline_state`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID，一台设备一行',
  MODIFY COLUMN `phase` enum('WARMUP','ADAPTIVE') NOT NULL DEFAULT 'WARMUP' COMMENT 'WARMUP=学习期（7~14 天）；ADAPTIVE=已进入自适应期',
  MODIFY COLUMN `warmup_start` date NULL COMMENT '学习期首日，取首个有活动数据的日期；显示“第 N 天”以它为准',
  MODIFY COLUMN `warmup_days` tinyint NOT NULL DEFAULT 14 COMMENT '学习期天数，默认 14；改它只影响展示，不改历史数据',
  MODIFY COLUMN `last_update_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次基线更新时刻';
ALTER TABLE `connectivity_event`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `online_at` datetime(3) NOT NULL COMMENT '本段在线区间起点；一行代表一段在线，不是一次事件',
  MODIFY COLUMN `duration_sec` int NULL COMMENT '本段在线时长；为 NULL 表示区间尚未闭合';
ALTER TABLE `consent_record`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `action` enum('GRANT','WITHDRAW') NOT NULL COMMENT 'GRANT=授权 / WITHDRAW=撤回；撤回是新增一行，不改旧行',
  MODIFY COLUMN `confirmed_by` bigint unsigned NULL COMMENT '代为确认的监护人 user_id；老人现场确认时与 user_id 二选一',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '记录时刻；合规凭证，任何情况下不得更新或删除';
ALTER TABLE `daily_briefing`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `stat_date` date NOT NULL COMMENT '简报覆盖的本地日期（Asia/Shanghai）',
  MODIFY COLUMN `source` enum('llm','template','insufficient') NOT NULL COMMENT 'llm=模型生成 / template=模板兜底 / insufficient=数据不足，App 按它显示徽标',
  MODIFY COLUMN `generated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '生成时刻；重跑覆盖为最新一次';
ALTER TABLE `data_request`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `user_id` bigint unsigned NULL COMMENT '发起人工单，必须是 owner',
  MODIFY COLUMN `type` enum('EXPORT','DELETE') NOT NULL COMMENT 'EXPORT=导出 / DELETE=删除；两者都不删告警与安全日志',
  MODIFY COLUMN `range_from` date NULL COMMENT '数据范围起（含），空=不限',
  MODIFY COLUMN `range_to` date NULL COMMENT '数据范围止（含），空=不限',
  MODIFY COLUMN `status` enum('PENDING','DONE','FAILED') NOT NULL DEFAULT 'PENDING' COMMENT 'PENDING 排队 / DONE 完成 / FAILED 失败',
  MODIFY COLUMN `file_path` varchar(255) NULL COMMENT '导出文件落地路径；DELETE 工单为空',
  MODIFY COLUMN `error_msg` varchar(200) NULL COMMENT '失败原因，给用户看的原文',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '建单时刻',
  MODIFY COLUMN `finished_at` datetime(3) NULL COMMENT '完成时刻；未完成时为空';
ALTER TABLE `device`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `firmware_ver` varchar(32) NULL COMMENT '固件版本，设备上报属性时顺带写入',
  MODIFY COLUMN `bound_at` datetime(3) NULL COMMENT '首次绑定时刻；解绑再绑不覆盖',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '档案创建时刻';
ALTER TABLE `device_sensor`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '首次发现该子设备的时刻',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次随终端上报同步的时刻';
ALTER TABLE `device_shadow`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID，一台设备一行快照',
  MODIFY COLUMN `accel_y` decimal(6,3) NULL COMMENT '加速度 Y 轴，单位 g',
  MODIFY COLUMN `accel_z` decimal(6,3) NULL COMMENT '加速度 Z 轴，单位 g',
  MODIFY COLUMN `online` tinyint(1) NOT NULL DEFAULT 0 COMMENT '1=在线；必须配合 updated_at 判断，单独读会误判（断电不会改成 0）',
  MODIFY COLUMN `rssi` smallint NULL COMMENT 'WiFi 信号强度 dBm',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次上报时刻；离线检测写 online=0 时必须保持本列不变';
ALTER TABLE `device_threshold`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID，一台设备一行',
  MODIFY COLUMN `applied_humi_high` decimal(5,1) NULL COMMENT '设备回报的湿度上限实际生效值；未回报过为空',
  MODIFY COLUMN `applied_gas_high` decimal(7,1) NULL COMMENT '设备回报的可燃气上限实际生效值；未回报过为空',
  MODIFY COLUMN `last_error` varchar(200) NULL COMMENT '最近一次下发失败原因（设备离线 / 通道未配置 / 上报超时）',
  MODIFY COLUMN `updated_by` bigint unsigned NULL COMMENT '修改期望值的家属 user_id，便于追责',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '期望值最近修改时刻',
  MODIFY COLUMN `applied_at` datetime(3) NULL COMMENT '设备最近一次回报生效值的时刻；与 updated_at 分开看才知道下发成没成';
ALTER TABLE `elder_profile`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID，一台设备一条；解绑即删本行',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '建档时刻';
ALTER TABLE `fall_sample`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `acc_x` decimal(6,3) NULL COMMENT '加速度 X 轴，单位 g',
  MODIFY COLUMN `acc_y` decimal(6,3) NULL COMMENT '加速度 Y 轴，单位 g',
  MODIFY COLUMN `acc_z` decimal(6,3) NULL COMMENT '加速度 Z 轴，单位 g',
  MODIFY COLUMN `gyro_y` decimal(8,2) NULL COMMENT '角速度 Y 轴，单位 °/s',
  MODIFY COLUMN `gyro_z` decimal(8,2) NULL COMMENT '角速度 Z 轴，单位 °/s',
  MODIFY COLUMN `magnitude` decimal(6,3) NULL COMMENT '三轴合模值，单位 g；失重 <0.5、撞击 >2.0 是跌倒判据',
  MODIFY COLUMN `sampled_at` datetime(3) NOT NULL COMMENT '采样时刻';
ALTER TABLE `home_status`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID，一台设备一行',
  MODIFY COLUMN `reason` varchar(64) NOT NULL DEFAULT 'ALL_CLEAR' COMMENT '等级原因码：ALL_CLEAR / FALL_ALERTING / DEVICE_OFFLINE 等',
  MODIFY COLUMN `since` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '进入当前等级的时刻',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近一次重算时刻';
ALTER TABLE `notification_log`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `event_id` bigint unsigned NULL COMMENT '对应告警；简报、上下线等非告警推送为空',
  MODIFY COLUMN `user_id` bigint unsigned NULL COMMENT '接收人；一人多端就是多行',
  MODIFY COLUMN `channel` enum('WS','PUSH','SMS') NOT NULL COMMENT 'WS 长连接 / PUSH 系统通知 / SMS 短信（未实现）',
  MODIFY COLUMN `status` enum('SENT','FAILED','READ') NOT NULL DEFAULT 'SENT' COMMENT 'SENT 已发出 / FAILED 失败 / READ 已读',
  MODIFY COLUMN `sent_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '发出时刻',
  MODIFY COLUMN `read_at` datetime(3) NULL COMMENT '客户端读取时刻；用于统计“多久才看到告警”',
  MODIFY COLUMN `retry_count` tinyint NOT NULL DEFAULT 0 COMMENT '已重试次数；超过上限即判 FAILED';
ALTER TABLE `safety_log`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `event_id` bigint unsigned NULL COMMENT '来源告警；手工补录时可为空',
  MODIFY COLUMN `alert_type` varchar(24) NULL COMMENT '告警类型快照，告警表枚举调整不影响历史日志',
  MODIFY COLUMN `summary` varchar(200) NOT NULL COMMENT '一句话结论，供长期跟踪翻看',
  MODIFY COLUMN `closed_at` datetime(3) NOT NULL COMMENT '闭环时刻';
ALTER TABLE `sensor_sample`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键，与 sampled_at 组成复合主键（分区键必须进主键）',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `value` decimal(10,3) NOT NULL COMMENT '读数，单位随 metric 变化（℃ / % / lx / ppm / g）',
  MODIFY COLUMN `sampled_at` datetime(3) NOT NULL COMMENT '采样时刻，按月 RANGE 分区键';
ALTER TABLE `sms_code`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `phone` varchar(11) NOT NULL COMMENT '接收验证码的手机号',
  MODIFY COLUMN `used` tinyint(1) NOT NULL DEFAULT 0 COMMENT '1=已使用；防止同一条码被重复提交',
  MODIFY COLUMN `created_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '发送时刻，过期判断基准';
ALTER TABLE `threshold_config`
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID',
  MODIFY COLUMN `metric` varchar(16) NOT NULL COMMENT '指标名：temperature / humidity / gas',
  MODIFY COLUMN `warn_value` decimal(10,3) NULL COMMENT '预警阈值，达到即提示',
  MODIFY COLUMN `crit_value` decimal(10,3) NULL COMMENT '紧急阈值，达到即按高等级告警处置',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近更新时刻';
ALTER TABLE `user_device_binding`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `user_id` bigint unsigned NOT NULL COMMENT '账号 ID，对应 app_user.id',
  MODIFY COLUMN `device_id` varchar(64) NOT NULL COMMENT '设备 ID；所有可见范围都由这张表决定',
  MODIFY COLUMN `bound_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) COMMENT '绑定生效时刻；重新邀请接受后会刷新';
ALTER TABLE `user_push_token`
  MODIFY COLUMN `id` bigint unsigned NOT NULL AUTO_INCREMENT COMMENT '主键',
  MODIFY COLUMN `user_id` bigint unsigned NOT NULL COMMENT '账号 ID；一人多端就是本表多行',
  MODIFY COLUMN `channel` enum('PUSH') NOT NULL DEFAULT 'PUSH' COMMENT '推送通道，当前仅 PUSH（鸿蒙系统通知）',
  MODIFY COLUMN `token` varchar(128) NOT NULL COMMENT '厂商推送 token，客户端启动时上报',
  MODIFY COLUMN `updated_at` datetime(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) COMMENT '最近刷新时刻，token 变更即覆盖';
ALTER TABLE `device_threshold` COMMENT='温度/湿度/可燃气阈值：期望值与设备实际生效值分开存';
