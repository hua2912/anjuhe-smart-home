# 安居鹤 · 端到端自测报告（登录 → 告警 ACK）

- 执行时间：2026-11-04 11:21 – 11:25（Asia/Shanghai）
- 被测对象：`anjuhe-server` 1.0.0（运行中，PID 8516，`http://127.0.0.1:8080`）+ 鸿蒙 App v1.0.8 的 API 契约
- 测试账号：演示家属 `13800138000`（GUARDIAN / owner）、网格员演示 `11111111111`（GRID）、物业演示 `12345678912`（PROPERTY）
- 测试设备：`demo_device_01`（名称「家」，当前离线，最后上报 11:09:52）

## 一、结论

**25 / 25 用例通过，0 失败。** 从「发验证码 → 登录拿 token → 拉设备 → 读影子 → 分页取告警 → 对 ALERTING 事件 ACK → 回读状态 → 落库核对」整条链路可用；角色权限矩阵（GUARDIAN / GRID / PROPERTY）与 WebSocket 鉴权、心跳均符合预期。

ACK 实操对象为真实告警 **id=85（DEVICE_OFFLINE，level 2）**：`ALERTING → ACKED`，`alert_ack` 新增 1 条 `(85, ACK, user 1, GUARDIAN)` 记录，接口/数据库/回读三处一致。未新建告警、未改动设备影子上报值。

> 说明：本机没有可用的 HarmonyOS 设备/模拟器（未找到 `hdc`），且工程为未签名 HAP，因此**未做 UI 点击级验证**；所有请求均按 `entry/src/main/ets/service/Api.ets` 中 App 的真实入参、Header 与调用顺序发出。

## 二、执行序列（与 App 代码对应）

| 步骤 | App 代码位置 | 实际请求 |
|---|---|---|
| 1. 发验证码 | `Api.requestCode()` | `POST /api/auth/send-code {"phone":"13800138000"}` |
| 2. 登录 | `Api.loginWith()` | `POST /api/auth/verify {"phone","code"}` → `token` |
| 3. 设备列表 | `Api.listDevices()` | `GET /api/devices` + `Authorization: Bearer` |
| 4. 实时影子 | `Api.getShadow()` | `GET /api/devices/{id}/shadow` |
| 5. 告警列表 | `Api.listEvents(id,'',50)` | `GET /api/devices/{id}/events?limit=20` |
| 6. ACK | `Api.ackEvent(id)` | `POST /api/events/85/ack {"note":""}` |
| 7. 回读 | `Api.getEventDetail()` | `GET /api/events/85` |

## 三、用例结果

| # | 用例 | 期望 | 实际 | 结果 |
|---|---|---|---|---|
| 01 | 健康检查 | UP + DB 可用 | `{"status":"UP","db":true}` | ✅ |
| 02 | 未登录访问受保护接口 | 401 | `401 UNAUTHORIZED` | ✅ |
| 03 | 伪造 token | 401 | `401 TOKEN_EXPIRED` | ✅ |
| 04 | 发送验证码 | 200 | `{"expiresIn":300}` | ✅ |
| 05 | 60 秒内重复发码 | 429 限流 | `429 RATE_LIMITED` | ✅ |
| 06 | 错误验证码 | 401 | `401 CODE_INVALID` | ✅ |
| 07 | 正确验证码登录 | token + 用户信息 | user id=1「演示家属」，`needProfile=false`，TTL 7200 | ✅ |
| 08 | 新手机号验证 | 引导注册，不发 token | `needProfile=true`，`user.id=0` | ✅ |
| 09 | 设备列表 | 1 台、GUARDIAN、owner | 「家」，`role=GUARDIAN`，`owner=true` | ✅ |
| 10 | 设备影子 | 传感器 + homeStatus | 11 项属性齐全，`homeStatus.level=2` | ✅ |
| 11 | 告警分页 | items + nextCursor | 20 条，游标正常 | ✅ |
| 12 | 告警详情 | evidence / acks | `rule=NO_REPORT_WITHIN_90S, timeoutSec=90` | ✅ |
| 13 | **ACK** | 200 + ACKED | `{"state":"ACKED","ackedAt":"...11:21:46"}` | ✅ |
| 14 | ACK 后详情 | state=ACKED + ack 记录 | `acks[0]={ACK,GUARDIAN,演示家属}` | ✅ |
| 15 | 数据库核对 | 状态与留痕 | `alert_event.state=ACKED`，`alert_ack` 新增 1 行 | ✅ |
| 16 | ACK 已 CLEARED 事件 | 幂等返回 CLEARED | `{"state":"CLEARED"}`，无新增记录 | ✅ |
| 17 | ACK 不存在事件 | 404 | `404 EVENT_NOT_FOUND` | ✅ |
| 18 | 访问未绑定设备 | 403 + 审计 | `403 NOT_DEVICE_MEMBER`，`authz_audit` 落 DENY | ✅ |
| 19 | 网格员列表 | 仅 FALL/SOS/GAS_SMOKE、设备名脱敏 | 只返回三类；名称「设备-1234」，无老人信息 | ✅ |
| 20 | 网格员看/ACK 离线告警 | 403 | `403 FORBIDDEN_ROLE` | ✅ |
| 21 | 网格员读简报 | 403 | `403 FORBIDDEN_ROLE` | ✅ |
| 22 | 物业看环境告警 | 403 | `403 FORBIDDEN_ROLE` | ✅ |
| 23 | 物业读统计 | 403 | `403 FORBIDDEN_ROLE` | ✅ |
| 24 | WebSocket 无 token | 拒绝握手 | 连接未建立（Closed） | ✅ |
| 25 | WebSocket 带 token + ping | Open + pong | `{"type":"pong"}` | ✅ |

## 四、关键证据

ACK 前（`GET /api/events/85`）：

```json
{"id":85,"type":"DEVICE_OFFLINE","level":2,"state":"ALERTING",
 "triggeredAt":"2026-11-04T10:50:12.513+08:00","ackedAt":null}
```

ACK 响应：

```json
{"state":"ACKED","ackedAt":"2026-11-04T11:21:46.4262972+08:00"}
```

ACK 后回读：

```json
{"id":85,"type":"DEVICE_OFFLINE","state":"ACKED",
 "acks":[{"action":"ACK","role":"GUARDIAN","by":"演示家属",
          "at":"2026-11-04T11:21:46.424+08:00"}],
 "deviceClearedAt":"2026-11-04T11:09:40.738+08:00"}
```

数据库：

```text
alert_event: id=85 state=ACKED device_cleared_at=2026-11-04 03:09:40.738
alert_ack:   id=84 event_id=85 action=ACK user_id=1 role=GUARDIAN created_at=03:21:46.424
```

## 五、发现的问题（按优先级）

1. **类型矩阵拒绝未留痕（中）—— 已修复，见第八节**
   `AccessService.deny()` 会写 `authz_audit`，但 `AlertService.restrictTypes()` 是直接 `throw ApiException.forbidden(...)`，绕过了审计。
   本次共触发 6 次越权拒绝，`authz_audit` 只记录到 3 条 DENY（briefing / stats / 非成员设备）；**网格员查看或 ACK 离线告警、物业查看环境告警这 3 次没有任何记录**。
   建议：`restrictTypes` 里改走 `access.deny(...)`，或在抛错前补一条 `audit(..., "FORBIDDEN_ROLE", "DENY")`。

2. **ACK 后索引数据不一致（中）**
   ACK 后 `shadow.activeAlert` 变为 `null`（该字段只取 `ALERTING`），但 `homeStatus.level` 仍为 `2`、`reason=ENV_ABNORMAL` —— 因为首页等级只在 CLEAR 时归零。
   结果：**首页可能仍是红色「环境异常」，但已经查不到活动告警**。若 App 的看板同时用这两个字段，会出现「红灯但没有可点进去的告警」。建议明确：ACK 后是否把 home level 降为 1，或 `activeAlert` 一并返回 ACKED 事件。

3. **ACK 接口不幂等（低）—— 已修复，见第八节**
   服务层只对 `CLEARED` 提前返回；对已 `ACKED` 的事件再次 ACK，仍会先 `INSERT alert_ack`，再 `UPDATE ... WHERE state IN ('PENDING','ALERTING')`（影响 0 行），从而产生重复留痕。App 端 `ack()` 有 `state !== 'ALERTING'` 的前置判断，正常点不出来；但接口层建议补一个 `state=ACKED` 的早返回。

4. **本次未覆盖的部分**
   - 设备当前离线，真实「在线 → 上报 → shadow.updated 推送」未覆盖；只验证了 WS 鉴权与心跳。
   - UI 层（整屏接管、震动、列表高亮）未做点击级验证，需要签名 HAP + 真机/模拟器。
   - CLEAR（处置结果提交）只验证了「已闭环事件幂等返回」，未新走一遍完整 CLEAR。

## 六. 数据副作用与清理

- `alert_event` id=85：`ALERTING → ACKED`（真实离线告警，未关闭；设备恢复上报后可继续处置）。
- `alert_ack` 新增 id=84（本次 ACK 留痕）。
- `sms_code` 新增几条演示验证码（已使用/过期）。
- `authz_audit` 新增 ALLOW/DENY 若干条（越权测试留痕）。
- 未创建新告警、未修改 `device_shadow` 的传感器读数、未触发全屏告警。
- 测试期间产生的 token 临时文件已删除。

## 七、复跑方法

服务端起在 8080 后，按 App 的顺序执行即可（PowerShell，JSON 用 UTF-8 文件避免中文/引号问题）：

```powershell
$dir = "$env:TEMP\anjuhe-e2e"; New-Item -ItemType Directory -Force $dir | Out-Null
function Post($path, $json) {
  $f = "$dir\body.json"; [IO.File]::WriteAllText($f, $json, (New-Object Text.UTF8Encoding($false)))
  curl.exe -s -X POST -H 'Content-Type: application/json' --data-binary "@$f" "http://127.0.0.1:8080$path"
}
Post '/api/auth/send-code' '{"phone":"13800138000"}'
$token = (Post '/api/auth/verify' '{"phone":"13800138000","code":"123456"}' | ConvertFrom-Json).token
$h = "Authorization: Bearer $token"
curl.exe -s -H $h 'http://127.0.0.1:8080/api/devices'
curl.exe -s -H $h 'http://127.0.0.1:8080/api/devices/demo_device_01/events?state=ALERTING'
curl.exe -s -X POST -H $h -H 'Content-Type: application/json' --data-binary '@body.json' `
  'http://127.0.0.1:8080/api/events/85/ack'
```

注意：`send-code` 同号 60 秒限流；验证码一次有效，重复跑要先重新发码。ACK 只对 `ALERTING`/`PENDING` 事件生效，已闭环事件会直接返回 `CLEARED`。

## 八、修复与回归（11:29 – 11:35）

### 8.1 改动

| 文件 | 改动 |
|---|---|
| `service/AccessService.java` | 新增 `denyAlertType()`：告警类型矩阵拒绝也写 `authz_audit` |
| `service/AlertService.java` | `restrictTypes()` 改走 `access.denyAlertType()`；ACK 对已 `ACKED` 事件早返回 |
| `repo/UserRepo.java` | `audit()` 改为 `@Transactional(propagation = REQUIRES_NEW)` |

### 8.2 修复过程中发现的新问题：审计被事务回滚

第一次回归时，网格员 **ACK** 的拒绝仍然没有落库（`authz_audit` 出现 id=577 的空洞）。原因：
`AlertService.ack()` 带 `@Transactional`，抛 403 时整个事务回滚，**连审计 INSERT 一起回滚**。
`detail()` 没有事务，所以它的拒绝能留下记录 —— 这也解释了为什么只有两条审计。

改为 `REQUIRES_NEW` 后验证：

```text
579 | actor=2 GRID | POST /api/events/85/ack | DENY   ✅
```

### 8.3 回归结果（临时实例 18080，关闭 AMQP，与线上同库）

| # | 用例 | 结果 |
|---|---|---|
| 01 | 健康检查 | UP / DB true ✅ |
| 02 | 未登录访问 | 401 ✅ |
| 03 | 演示账号登录 | 演示家属 / TTL 7200 ✅ |
| 04 | 设备列表 | 1 台 / GUARDIAN ✅ |
| 05 | 影子 | 温度 22.51 / homeLevel 2 ✅ |
| 06 | 事件分页 | 最新 88 / ACKED ✅ |
| 07 | 详情 85 | ACKED / 1 条 ack ✅ |
| 08 | **重复 ACK** | 200 返回原 ACK 时间，`alert_ack` 仍 1 行 ✅ |
| 09 | ACK 已 CLEARED | 幂等返回 CLEARED ✅ |
| 10 | ACK 不存在事件 | 404 ✅ |
| 11 | 非成员设备 | 403 ✅ |
| 12 | 网格员列表 | 37 条，仅 FALL/GAS_SMOKE/SOS，设备名「设备-1234」、无老人信息 ✅ |
| 13 | 物业列表 | 14 条，仅 GAS_SMOKE ✅ |
| 14 | WebSocket | token→pong；无 token→1008「未登录或登录已过期」✅ |

> WebSocket 用 Node 24 客户端复核。早先 .NET `ClientWebSocket` 报
> `Connection 标头值 "upgrade, keep-alive" 无效`，是客户端对 Tomcat 响应头的严格校验问题，
> 同一 token 用 Node 连接正常，服务端无缺陷。

### 8.4 尚未处理

- **问题 2（ACK 后 homeLevel=2 但 activeAlert=null）未改**：属于产品语义选择（ACK 不等于处置完成），
  建议确认后再决定是否把 home level 降到 1，或让 `activeAlert` 一并返回 ACKED 事件。
- **线上 8080 仍是旧进程**（11:07 启动）。修复已编译进
  `target/anjuhe-server-1.0.0.jar`，需在 IDEA 里重启服务端才会生效；本次回归用的是 18080 临时实例。

## 九、设备告警被静默丢弃：根因与修复（11:44 – 11:51）

### 9.1 现象

| 事实 | 数据 |
|---|---|
| 今天收到的设备告警消息（`sys/messages/up`） | **10 条**（env / sos，含 ON/OFF） |
| 今天入库的 `source=DEVICE` 事件 | **0 条** |
| 最后一条设备告警 | 11-03 22:30（`seq=17`），之后全是服务端阈值派生的 `source=SERVER` |
| 日志「设备告警入库」/「设备重新触发」 | 0 条 / 0 条 |

11:37 的链路：

```text
11:37:56.522  env ON  seq=1 → 撞 id=11 的 seq=1（11-02 的 FALL）→ 丢弃
11:37:56.856  属性上报触发阈值 → ENV_ABNORMAL(seq=62, SERVER) ← App 只看到这条
11:37:59.965  sos ON  seq=2 → 撞 id=10 的 seq=2 → 丢弃
11:38:03.780  sos OFF seq=3 → 没有可解除的告警（marked=0）→ 无效果
```

### 9.2 根因链

1. 固件 `z3_rule.c` 里 `s_st.seq = 0` 初始化，**每次上电从 1 重新计数**；
2. `alert_event` 的 `UNIQUE(device_id, seq)` 是**全生命周期**的；
3. `IotDaIngestService` 撞唯一键后只 `log.debug` 静默丢弃（注释写「补报重发会撞，跳过即可」）；
4. 服务端派生告警的 `nextSeq` 与设备 `seq` **共用号段**，服务端每建一条就把号段往前推，设备重启后更追不上。

结果：设备每次重启/重连后的告警全部撞历史行，App 自然收不到（服务端没建事件，也就没有 `alert.created`）。跌倒/求助只走设备消息，受影响最大；温湿度有服务端阈值兜底，所以看起来「只是延迟」。

### 9.3 改动

| 文件 | 改动 |
|---|---|
| `repo/AlertRepo.java` | 新增 `existsEvent(deviceId, type, triggeredAt)` |
| `ingress/IotDaIngestService.java` | 新增 `saveDeviceAlert()`：撞 seq 后按「同类型 + 同 eventTime」判重，真重复返回 -1；不同事件用 `nextSeq` 重新编号入库并打 WARN |
| `ingress/IotDaIngestService.java` | 迟到超过 120 秒的告警**只入库、不推送**（补传的历史事件不再整屏弹）；`applyAlarm` 改为包可见便于测试 |

### 9.4 回归测试

新增 `src/test/java/com/anjuhe/server/ingress/`：

- `DeviceAlertSeqTest`：seq 撞车的新事件重新编号入库；同类型同时刻重发只入一行。
- `LateAlertPushTest`：2 小时前的补传告警入库但不调 `alertCreated`；刚发生的告警正常推送。

```text
Tests run: 4, Failures: 0, Errors: 0, Skipped: 0
```

日志实测：

```text
WARN  设备 seq 冲突（seq=1 已被历史行占用），事件不同，重新编号 seq=64 ...
INFO  设备告警 ... type=SOS seq=1 eventTime=2026-11-04T01:51:07
INFO  迟到告警只入库不推送：... 延迟 7200s
```

### 9.5 行为变化与遗留

- 重编号只影响服务端去重键，`triggered_at`、`evidence`、展示内容都保持原样。
- 同一事件的重发仍幂等（`type + triggered_at`），不会重复入历史。
- **仍需固件侧修**：`seq` 持久化到 flash（否则每次重启都靠服务端补救）+ 200 条/24h 离线队列。
- **仍需 App/推送侧修**：WS 重连带 `lastEventId` 补发，或 `on('open')` 后强制 `loadReal()`。
- 8080 上的旧进程（PID 69276，11:37 启动）仍是修复前的代码，需重启。

## 十、固件侧：seq 持久化 + 离线队列落 flash（18:30 – 18:40）

固件工程：`Z:\home\huahai\iot-code\txsmartropenharmony\vendor\isoftstone\rk2206\samples\e1_iot_smart_home_hwiot`

### 10.1 改了什么

| 文件 | 改动 |
|---|---|
| `include/alarm_queue.h` | 队列容量 32 → 168；`seq` 改 32 位；结构体加 `origin`/`epoch`；`alarm_q_event_time` 改为接收整条事件 |
| `src/alarm_queue.c` | 整体重写：seq 落 flash（CUSTOM+5）、队列环形落 flash（CUSTOM+7..+30）、头 A/B 双份（CUSTOM+6/+31）、入队时钉住绝对 epoch |
| `include/iot.h` / `src/iot.c` | `send_alarm_event_to_mqtt` 的 `seq` 参数改 `uint32_t` |
| `iot_smart_home_example.c` | 补报时改传 `&evt`，让事件时间来自入队时钉住的 epoch |

### 10.2 flash 布局

| 槽 | 用途 |
|---|---|
| CUSTOM+1 | NFC 上次 IP（原有） |
| CUSTOM+2..+4 | device_id / 密钥两段（原有） |
| **CUSTOM+5** | **seq 记录**（magic + uint32 + 校验） |
| **CUSTOM+6 / +31** | **队列头 A/B**（magic + gen + head + count + 校验，交替写） |
| **CUSTOM+7..+30** | **24 槽 × 7 条 × 8 字节 = 168 条事件** |

每条事件 8 字节：`type/state/cause` 打包 1 字节 + `seq` 24 位 + `epoch` 32 位。

### 10.3 行为

- **seq 跨重启递增**：上电从 flash 接着上次的号，不再从 1 开始撞服务端的 `UNIQUE(device_id, seq)`。
- **掉电保留**：入队先写记录 → 再写头 → 最后写 seq；出队发成功才写头。掉电最多丢最后一条，或重发一条（服务端按 `(deviceId, seq)` 去重，重发无害）。
- **头 A/B 双份**：每次只写另一份，写坏一份还有一份，不会因一次掉电丢整队。
- **事件时间绝对化**：入队时若已 NTP 校时，就把 epoch 钉进记录；补报几十天前的事件也不会被算成“现在”。没校时的旧事件不带 `eventTime`，让平台用接收时间兜底。
- **队满**：168 条满后丢新事件并计数（`alarm_q_dropped`），不再覆盖旧的跌倒/求助。

### 10.4 未验证 / 风险

- 本机没有 RK2206 交叉编译工具链，**没有编译过**；只做了括号配平 + 队列算法（打包/解包/环形绕圈/槽边界）的本地模拟校验（`fw-patch/check_*.py`）。
- 需要在 Linux 侧 `hb build` 验证编译，再烧录做三项实测：
  1. 重启两次，看串口 `alarm_q: ready, pending=0 seq=N` 的 N 是否递增；
  2. 断网后触发 K3 / 环境告警，恢复后看服务端是否收到带旧 `eventTime` 的 `messages/up`；
  3. 断网期间直接断电重启，恢复供电后看 `pending=k` 是否把未发事件补出来。
- 队列容量 168 而非需求的 200：flash 自定义区只剩 27 个 64B 槽（CUSTOM+5..+31），8 字节/条已是最紧凑编码。
- 原文件已备份在 `fw-patch/orig/`，改动后的版本在 `fw-patch/new/`，可直接对比。


