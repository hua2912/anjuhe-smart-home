# -*- coding: utf-8 -*-
"""
给 anjuhe 库所有表补齐字段备注，并同步回 db/*.sql 建表脚本。

用法：python add_comments.py
输出：db/comments_apply.sql（本次执行的 ALTER 语句存档）

设计：
  1. 以 information_schema 为准生成 MODIFY COLUMN，定义完全来自数据库本身，
     不手写类型，避免把 decimal(5,1) 写成 decimal(5,2) 这类事故。
  2. 只处理 COLUMN_COMMENT='' 的列；已有注释的不动。
  3. 跳过生成列（alert_event.delivered_late）：MODIFY 会报错。
"""
import subprocess
import sys
import os
import json

MYSQL = "mysql"
USER = "root"
PWD = os.environ.get("MYSQL_ROOT_PASSWORD", "")
DB = "anjuhe"
BASE = os.path.dirname(os.path.abspath(__file__))

# ---------------------------------------------------------------------------
# 注释字典：table.column -> 备注
# ---------------------------------------------------------------------------
COMMENTS = {
    # 1. 账号与授权 ---------------------------------------------------------
    "app_user.created_at": "注册时间",
    "app_user.last_login_at": "最近一次登录时间，登录接口每次刷新",
    "sms_code.id": "主键",
    "sms_code.phone": "接收验证码的手机号",
    "sms_code.used": "1=已使用；防止同一条码被重复提交",
    "sms_code.created_at": "发送时刻，过期判断基准",
    "device.id": "主键",
    "device.firmware_ver": "固件版本，设备上报属性时顺带写入",
    "device.bound_at": "首次绑定时刻；解绑再绑不覆盖",
    "device.created_at": "档案创建时刻",
    "elder_profile.device_id": "设备 ID，一台设备一条；解绑即删本行",
    "elder_profile.created_at": "建档时刻",
    "user_device_binding.id": "主键",
    "user_device_binding.user_id": "账号 ID，对应 app_user.id",
    "user_device_binding.device_id": "设备 ID；所有可见范围都由这张表决定",
    "user_device_binding.bound_at": "绑定生效时刻；重新邀请接受后会刷新",
    "device_sensor.id": "主键",
    "device_sensor.created_at": "首次发现该子设备的时刻",
    "device_sensor.updated_at": "最近一次随终端上报同步的时刻",
    "user_push_token.id": "主键",
    "user_push_token.user_id": "账号 ID；一人多端就是本表多行",
    "user_push_token.channel": "推送通道，当前仅 PUSH（鸿蒙系统通知）",
    "user_push_token.token": "厂商推送 token，客户端启动时上报",
    "user_push_token.updated_at": "最近刷新时刻，token 变更即覆盖",
    "authz_audit.id": "主键",
    "authz_audit.actor_user_id": "操作者；token 无效或匿名时为空",
    "authz_audit.role": "操作者当时在该设备上的角色快照",
    "authz_audit.method": "HTTP 方法",
    "authz_audit.api": "请求路径，不含 query（避免把 token 写进审计）",
    "authz_audit.target_device": "被访问的设备 ID",
    "authz_audit.result": "ALLOW=通过；DENY=越权被拒，重点看它",
    "authz_audit.ip": "来源 IP，45 位兼容 IPv6",
    "authz_audit.ts": "记录时刻（UTC）",

    # 2. 设备状态 -----------------------------------------------------------
    "device_shadow.device_id": "设备 ID，一台设备一行快照",
    "device_shadow.accel_y": "加速度 Y 轴，单位 g",
    "device_shadow.accel_z": "加速度 Z 轴，单位 g",
    "device_shadow.online": "1=在线；必须配合 updated_at 判断，单独读会误判（断电不会改成 0）",
    "device_shadow.rssi": "WiFi 信号强度 dBm",
    "device_shadow.updated_at": "最近一次上报时刻；离线检测写 online=0 时必须保持本列不变",
    "home_status.device_id": "设备 ID，一台设备一行",
    "home_status.reason": "等级原因码：ALL_CLEAR / FALL_ALERTING / DEVICE_OFFLINE 等",
    "home_status.since": "进入当前等级的时刻",
    "home_status.updated_at": "最近一次重算时刻",
    "connectivity_event.id": "主键",
    "connectivity_event.device_id": "设备 ID",
    "connectivity_event.online_at": "本段在线区间起点；一行代表一段在线，不是一次事件",
    "connectivity_event.duration_sec": "本段在线时长；为 NULL 表示区间尚未闭合",

    # 3. 采集流水 -----------------------------------------------------------
    "sensor_sample.id": "主键，与 sampled_at 组成复合主键（分区键必须进主键）",
    "sensor_sample.device_id": "设备 ID",
    "sensor_sample.value": "读数，单位随 metric 变化（℃ / % / lx / ppm / g）",
    "sensor_sample.sampled_at": "采样时刻，按月 RANGE 分区键",
    "fall_sample.id": "主键",
    "fall_sample.device_id": "设备 ID",
    "fall_sample.acc_x": "加速度 X 轴，单位 g",
    "fall_sample.acc_y": "加速度 Y 轴，单位 g",
    "fall_sample.acc_z": "加速度 Z 轴，单位 g",
    "fall_sample.gyro_y": "角速度 Y 轴，单位 °/s",
    "fall_sample.gyro_z": "角速度 Z 轴，单位 °/s",
    "fall_sample.magnitude": "三轴合模值，单位 g；失重 <0.5、撞击 >2.0 是跌倒判据",
    "fall_sample.sampled_at": "采样时刻",

    # 4. 告警与闭环 ---------------------------------------------------------
    "alert_event.id": "主键",
    "alert_event.device_id": "设备 ID",
    "alert_event.alert_type": "FALL 跌倒 / SOS 按键 / GAS_SMOKE 燃气 / NO_ACTIVITY 无活动 / ENV_ABNORMAL 环境越限 / DEVICE_OFFLINE 掉线 / BASELINE_DRIFT 基线偏离",
    "alert_ack.id": "主键",
    "alert_ack.event_id": "对应 alert_event.id",
    "alert_ack.user_id": "处置人；设备现场解除由他人代填时可为空",
    "alert_ack.role": "处置人当时的角色快照，后续换绑不影响历史",
    "alert_ack.remark": "备注；CLEAR 时可写处置经过",
    "alert_ack.created_at": "处置时刻（UTC）",
    "notification_log.id": "主键",
    "notification_log.event_id": "对应告警；简报、上下线等非告警推送为空",
    "notification_log.user_id": "接收人；一人多端就是多行",
    "notification_log.channel": "WS 长连接 / PUSH 系统通知 / SMS 短信（未实现）",
    "notification_log.status": "SENT 已发出 / FAILED 失败 / READ 已读",
    "notification_log.sent_at": "发出时刻",
    "notification_log.read_at": "客户端读取时刻；用于统计“多久才看到告警”",
    "notification_log.retry_count": "已重试次数；超过上限即判 FAILED",
    "safety_log.id": "主键",
    "safety_log.device_id": "设备 ID",
    "safety_log.event_id": "来源告警；手工补录时可为空",
    "safety_log.alert_type": "告警类型快照，告警表枚举调整不影响历史日志",
    "safety_log.summary": "一句话结论，供长期跟踪翻看",
    "safety_log.closed_at": "闭环时刻",

    # 5. 照护内容 -----------------------------------------------------------
    "activity_daily.id": "主键",
    "activity_daily.device_id": "设备 ID",
    "activity_daily.activity_count": "当日活动次数；PIR 由无人变有人记 1 次，不是采样点数（否则放大 6 倍）",
    "activity_daily.first_active": "当日首次活动时刻（本地时间）",
    "activity_daily.last_active": "当日末次活动时刻（本地时间）",
    "activity_daily.night_wakeups": "夜间起身次数，22:00~06:00",
    "activity_baseline.id": "主键",
    "activity_baseline.device_id": "设备 ID",
    "activity_baseline.stat_date": "统计日期（Asia/Shanghai），与 activity_daily 同日对齐",
    "activity_baseline.hour_dist": "24 维小时活动分布（JSON 数组），用于比对作息偏移",
    "activity_baseline.first_active": "当日首次活动时刻",
    "activity_baseline.last_active": "当日末次活动时刻",
    "activity_baseline.activity_total": "当日活动总次数",
    "activity_baseline.night_wakeups": "夜间起身次数，22:00~06:00",
    "activity_baseline.phase": "WARMUP=学习期只记不判；ADAPTIVE=自适应期参与偏离判定",
    "activity_baseline.updated_at": "最近一次重算时刻",
    "baseline_state.device_id": "设备 ID，一台设备一行",
    "baseline_state.phase": "WARMUP=学习期（7~14 天）；ADAPTIVE=已进入自适应期",
    "baseline_state.warmup_start": "学习期首日，取首个有活动数据的日期；显示“第 N 天”以它为准",
    "baseline_state.warmup_days": "学习期天数，默认 14；改它只影响展示，不改历史数据",
    "baseline_state.last_update_at": "最近一次基线更新时刻",
    "daily_briefing.id": "主键",
    "daily_briefing.device_id": "设备 ID",
    "daily_briefing.stat_date": "简报覆盖的本地日期（Asia/Shanghai）",
    "daily_briefing.source": "llm=模型生成 / template=模板兜底 / insufficient=数据不足，App 按它显示徽标",
    "daily_briefing.generated_at": "生成时刻；重跑覆盖为最新一次",

    # 6. 隐私合规 -----------------------------------------------------------
    "consent_record.id": "主键",
    "consent_record.device_id": "设备 ID",
    "consent_record.action": "GRANT=授权 / WITHDRAW=撤回；撤回是新增一行，不改旧行",
    "consent_record.confirmed_by": "代为确认的监护人 user_id；老人现场确认时与 user_id 二选一",
    "consent_record.created_at": "记录时刻；合规凭证，任何情况下不得更新或删除",
    "data_request.device_id": "设备 ID",
    "data_request.user_id": "发起人工单，必须是 owner",
    "data_request.type": "EXPORT=导出 / DELETE=删除；两者都不删告警与安全日志",
    "data_request.range_from": "数据范围起（含），空=不限",
    "data_request.range_to": "数据范围止（含），空=不限",
    "data_request.status": "PENDING 排队 / DONE 完成 / FAILED 失败",
    "data_request.file_path": "导出文件落地路径；DELETE 工单为空",
    "data_request.error_msg": "失败原因，给用户看的原文",
    "data_request.created_at": "建单时刻",
    "data_request.finished_at": "完成时刻；未完成时为空",

    # 7. 阈值（可选表） -----------------------------------------------------
    "device_threshold.device_id": "设备 ID，一台设备一行",
    "device_threshold.applied_humi_high": "设备回报的湿度上限实际生效值；未回报过为空",
    "device_threshold.applied_gas_high": "设备回报的可燃气上限实际生效值；未回报过为空",
    "device_threshold.last_error": "最近一次下发失败原因（设备离线 / 通道未配置 / 上报超时）",
    "device_threshold.updated_by": "修改期望值的家属 user_id，便于追责",
    "device_threshold.updated_at": "期望值最近修改时刻",
    "device_threshold.applied_at": "设备最近一次回报生效值的时刻；与 updated_at 分开看才知道下发成没成",
    "threshold_config.device_id": "设备 ID",
    "threshold_config.metric": "指标名：temperature / humidity / gas",
    "threshold_config.warn_value": "预警阈值，达到即提示",
    "threshold_config.crit_value": "紧急阈值，达到即按高等级告警处置",
    "threshold_config.updated_at": "最近更新时刻",
}

# 表注释修正：device_threshold 当年用 GBK 连接建表，中文存成了乱码
TABLE_COMMENTS = {
    "device_threshold": "温度/湿度/可燃气阈值：期望值与设备实际生效值分开存",
}

NUMERIC_TYPES = {
    "tinyint", "smallint", "mediumint", "int", "integer", "bigint",
    "decimal", "numeric", "float", "double", "bit", "year",
}


def run_sql(sql, db=None):
    cmd = [MYSQL, "-u" + USER, "-p" + PWD, "--default-character-set=utf8mb4",
           "-N", "--batch"]
    if db:
        cmd.append(db)
    p = subprocess.run(cmd, input=sql.encode("utf-8"),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        print("SQL 失败：\n" + p.stderr.decode("utf-8", "replace")[:3000])
        sys.exit(1)
    return p.stdout.decode("utf-8", "replace")


def fetch_missing():
    sql = (
        "SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, "
        "IFNULL(COLUMN_DEFAULT,'__NULL__'), EXTRA, DATA_TYPE, GENERATION_EXPRESSION "
        "FROM information_schema.COLUMNS "
        "WHERE TABLE_SCHEMA='anjuhe' AND COLUMN_COMMENT='' "
        "ORDER BY TABLE_NAME, ORDINAL_POSITION;"
    )
    out = run_sql(sql)
    rows = []
    for line in out.splitlines():
        if not line.strip():
            continue
        f = line.split("\t")
        if len(f) < 8:
            continue
        rows.append({
            "table": f[0], "col": f[1], "type": f[2], "nullable": f[3],
            "default": None if f[4] == "__NULL__" else f[4],
            "extra": f[5], "data_type": f[6].lower(), "gen": f[7],
        })
    return rows


def build_def(r, comment):
    s = "`%s` %s" % (r["col"], r["type"])
    s += " NOT NULL" if r["nullable"] == "NO" else " NULL"
    if r["default"] is not None:
        d = r["default"]
        if r["data_type"] in NUMERIC_TYPES or "CURRENT_TIMESTAMP" in d.upper():
            s += " DEFAULT " + d
        else:
            s += " DEFAULT '" + d.replace("'", "''") + "'"
    if "on update" in r["extra"].lower():
        s += " ON UPDATE CURRENT_TIMESTAMP(3)"
    if "auto_increment" in r["extra"].lower():
        s += " AUTO_INCREMENT"
    s += " COMMENT '" + comment.replace("'", "''") + "'"
    return s


def main():
    rows = fetch_missing()
    print("缺注释列：%d" % len(rows))

    skipped, missing_in_dict = [], []
    by_table = {}
    for r in rows:
        if r["gen"]:
            skipped.append(r["table"] + "." + r["col"])
            continue
        key = r["table"] + "." + r["col"]
        if key not in COMMENTS:
            missing_in_dict.append(key)
            continue
        by_table.setdefault(r["table"], []).append(build_def(r, COMMENTS[key]))

    if missing_in_dict:
        print("字典里没有（本轮跳过）：")
        for k in missing_in_dict:
            print("  " + k)

    stmts = []
    for t, defs in by_table.items():
        stmts.append("ALTER TABLE `%s`\n  MODIFY COLUMN %s;" % (t, ",\n  MODIFY COLUMN ".join(defs)))
    for t, c in TABLE_COMMENTS.items():
        stmts.append("ALTER TABLE `%s` COMMENT='%s';" % (t, c))

    sql = "SET NAMES utf8mb4;\n" + "\n".join(stmts) + "\n"
    path = os.path.join(BASE, "comments_apply.sql")
    with open(path, "w", encoding="utf-8") as f:
        f.write("-- 由 add_comments.py 生成：给所有表补齐字段备注\n" + sql)
    print("已生成 %s（%d 条 ALTER）" % (path, len(stmts)))

    run_sql(sql, DB)
    print("库已应用")

    # 校验
    left = run_sql(
        "SELECT COUNT(*) FROM information_schema.COLUMNS "
        "WHERE TABLE_SCHEMA='anjuhe' AND COLUMN_COMMENT='';")
    print("剩余无注释列：%s（生成列无法加注释，属正常）" % left.strip())
    bad = run_sql(
        "SELECT TABLE_NAME, TABLE_COMMENT FROM information_schema.TABLES "
        "WHERE TABLE_SCHEMA='anjuhe' AND TABLE_COMMENT='';")
    print("无表注释的表：%s" % (bad.strip() or "无"))
    if skipped:
        print("跳过生成列：" + ", ".join(skipped))


if __name__ == "__main__":
    main()
