package com.anjuhe.server.ingress;

import java.math.BigDecimal;
import java.time.Duration;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.job.DeviceOnlineJob;
import com.anjuhe.server.repo.ActivityRepo;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.ThresholdRepo;
import com.anjuhe.server.service.AlertNotifyService;
import com.anjuhe.server.service.SensorService;
import com.anjuhe.server.service.ThresholdService;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * IoTDA 上行报文的统一入口：AMQP 收到什么，这里就落什么。
 *
 * <p>物模型以固件为准（《实现计划-北向.md》2.1），只有【1 个服务 smartHome】：
 * <ul>
 *   <li><b>属性上报</b> {@code sys/properties/report} → 只写影子。<b>不在这里派生告警</b>。
 *       固件的属性是"可变集合"（accelMag&lt;0 那拍 4 个加速度整组不报），所以只更新出现过的字段。</li>
 *   <li><b>告警</b> {@code sys/messages/up} → 建/关 {@code alert_event}。
 *       固件上报的是状态（{@code alarmState: ON/OFF}），ON 开区间、OFF 闭区间，
 *       {@code duration_sec} 由 {@link AlertRepo#closeByType} 配对算出。</li>
 * </ul>
 *
 * <p>注意告警<b>只认 messages/up</b>，不靠比对影子翻转派生 —— 否则属性与消息两条都到时会重复建告警。
 */
@Service
public class IotDaIngestService {

    private static final Logger log = LoggerFactory.getLogger(IotDaIngestService.class);

    /** 固件 eventTime 格式：yyyyMMddTHHmmssZ（UTC，无分隔符） */
    private static final DateTimeFormatter EVENT_TIME = DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss'Z'");

    /**
     * 超过这个延迟的告警只入库、不推送（单位：秒）。
     * 断网补传的事件可能是几十分钟前的，再整屏弹出来只会吓人；列表里能看到即可。
     */
    private static final long PUSH_MAX_LAG_SEC = 120L;

    private final DeviceRepo deviceRepo;
    private final AlertRepo alertRepo;
    private final ActivityRepo activityRepo;
    /** 终端下传感器档案的唯一维护者（属性上报后按影子刷新） */
    private final SensorService sensorService;
    /** 推送一律走它：按角色过滤 + payload 格式统一（勿在此处直接 ws.push） */
    private final AlertNotifyService notify;
    /** 上报即「我还活着」：在这里补开在线区间 / 解除离线告警 */
    private final DeviceOnlineJob deviceOnlineJob;
    /** 设备回报的阈值（threshold_report）落库，App 才能看到「实际生效值」 */
    private final ThresholdService thresholdService;
    /** 家属设定的阈值：环境判定优先用它（下发通道不可用时云端照样生效） */
    private final ThresholdRepo thresholdRepo;
    private final ObjectMapper json;
    private final BigDecimal gasHigh;
    /** 温度是【双端】判定：高于 tempHighC 或低于 tempLowC 都算异常（与固件 TEMP_ALARM_LOW_C 对齐） */
    private final BigDecimal tempHighC;
    private final BigDecimal tempLowC;
    private final BigDecimal humiHighPct;

    private final java.util.Set<String> firstPropertySeen = ConcurrentHashMap.newKeySet();
    /** 上一拍的人体红外状态，用来识别 OFF→ON 的「一次活动」（见 ActivityRepo 口径说明） */
    private final Map<String, String> lastPresence = new ConcurrentHashMap<>();

    /**
     * 每台设备最近一次「可燃气超阈值」的采样时刻（epoch ms）。
     *
     * <p>为什么需要它：固件是按**自己的采样**判定环境异常并立刻发 {@code env} 的，
     * 而属性上报是 10 秒一次 —— 峰值经常落在两次上报之间。
     * 实测就出现过：固件报 env 的那一刻，服务端拿到的 gas 已经回落到 11 ppm，
     * 于是「可燃气超标」被错判成「温湿度异常」。
     * 所以改判判据不能看"当前这一拍"，要看"最近一段时间内有没有超限采样"。
     */
    private final Map<String, Long> lastGasOverMs = new ConcurrentHashMap<>();

    /** 回看窗口：固件判定与服务端采样不同步，给 3 分钟余量 */
    private static final long ENV_CAUSE_WINDOW_MS = 180_000L;

    public IotDaIngestService(DeviceRepo deviceRepo, AlertRepo alertRepo,
                              ActivityRepo activityRepo, AlertNotifyService notify, ObjectMapper json,
                              SensorService sensorService, DeviceOnlineJob deviceOnlineJob,
                              ThresholdService thresholdService, ThresholdRepo thresholdRepo,
                              @Value("${anjuhe.alert.gas-alarm-ppm:500.0}") BigDecimal gasHigh,
                              @Value("${anjuhe.alert.temp-alarm-c:40.0}") BigDecimal tempHighC,
                              @Value("${anjuhe.alert.temp-alarm-low-c:0.0}") BigDecimal tempLowC,
                              @Value("${anjuhe.alert.humi-alarm-pct:80.0}") BigDecimal humiHighPct) {
        this.deviceRepo = deviceRepo;
        this.alertRepo = alertRepo;
        this.activityRepo = activityRepo;
        this.notify = notify;
        this.json = json;
        this.sensorService = sensorService;
        this.deviceOnlineJob = deviceOnlineJob;
        this.thresholdService = thresholdService;
        this.thresholdRepo = thresholdRepo;
        this.gasHigh = gasHigh;
        this.tempHighC = tempHighC;
        this.tempLowC = tempLowC;
        this.humiHighPct = humiHighPct;
    }

    /**
     * 处理一条 AMQP 原生报文 —— 整个数据接入层唯一的业务入口。
     *
     * 三步分流，顺序不能换：
     *   ① 取 device_id 并确认设备已登记（未登记直接忽略，避免脏数据进库）；
     *   ② resource 含 "property" → 属性上报，更新影子 + 阈值判定；
     *   ③ resource 含 "message" → 设备消息，先判阈值回报，再判告警。
     *
     * 为什么阈值回报要排在告警前面：两者共用 sys/messages/up 这一个 topic，
     * 靠字段名区分。如果先按 alarmType 找，阈值回报会被当成"不含 alarmType 的消息"
     * 直接忽略 —— 表现就是 App 里阈值永远停在「待生效」。
     *
     * 整个方法在一个事务里：影子更新、告警入库、home_status 变更要么全成要么全不成；
     * 但**推送（WS）在事务外发**，避免回滚后界面已经弹了告警、库里却没有。
     */
    @Transactional
    public void handle(JsonNode root) {
        JsonNode notify = root.path("notify_data");
        String deviceId = text(notify.path("header"), "device_id");
        if (deviceId == null) {
            log.warn("AMQP 报文里没有 device_id，原文：{}", abbreviate(root.toString()));
            return;
        }
        if (deviceRepo.findByDeviceId(deviceId) == null) {
            // 设备还没入库：先让 App 侧添加（或跑一次 db/anjuhe_schema.sql 的种子）
            log.warn("收到未登记设备的上报，已忽略：{}", deviceId);
            return;
        }

        String resource = root.path("resource").asText("");
        if (resource.contains("property")) {
            for (JsonNode svc : notify.path("body").path("services")) {
                applyProperties(deviceId, svc.path("properties"));
            }
        } else if (resource.contains("message")) {
            JsonNode body = notify.path("body");
            // 不截断：设备消息低频，排查"告警为什么没入库"时 body 的真实结构是唯一线索。
            log.info("收到设备消息：body={}", body.toString());

            /*
             * ⚠️ 不能假设 body 就是 {"name":"alarm","id":"..","content":{...}}。
             * 实测 IoTDA 转发 device.message 时 body 结构会变（曾出现 body.name 为空），
             * 所以这里按「内容特征」找：递归找第一个带 alarmType 的对象，兼容
             *   ① {"name":"alarm","content":{"alarmType":...}}
             *   ② {"serviceId":"smartHome","alarmType":...}（content 被平铺）
             *   ③ {"content":"{\"alarmType\":...}"}（content 是 JSON 字符串）
             * 结构再怎么变，alarmType 这个名字由固件固定，不会变。
             */
            // 阈值回报优先判：它和告警走同一个 messages/up，靠字段名区分
            JsonNode thr = findThresholdPayload(body, 0);
            if (thr != null) {
                thresholdService.applyReport(deviceId,
                        decimalOrNull(thr.path("tempHigh")),
                        decimalOrNull(thr.path("humiHigh")),
                        decimalOrNull(thr.path("gasHigh")));
                return;
            }
            JsonNode payload = findAlarmPayload(body, 0);
            if (payload != null) {
                applyAlarm(deviceId, payload);
            } else {
                log.info("这条设备消息不含 alarmType，不是告警，已忽略");
            }
        } else {
            // 同样提到 info：如果 IoTDA 哪天改了 resource 取值（如 device.status），
            // 保持 debug 会让人完全看不到报文。
            log.info("收到未处理的 resource={}，原文={}", resource, abbreviate(root.toString()));
        }
    }

    // ---------------- 属性 ----------------

    private void applyProperties(String deviceId, JsonNode p) {
        if (firstPropertySeen.add(deviceId)) {
            // 只打第一次：用来确认"AMQP 真的通了、数据真的进来了"，之后每 10 秒一条会刷屏
            log.info("首次收到设备属性上报：{}，属性 = {}", deviceId, abbreviate(p.toString()));
        }
        BigDecimal mag = bd(p, "accelMag");
        String presence = text(p, "presence");
        deviceRepo.upsertShadow(deviceId,
                bd(p, "temperature"), bd(p, "humidity"), bd(p, "illumination"), bd(p, "gas"),
                presence,
                bd(p, "accelX"), bd(p, "accelY"), bd(p, "accelZ"), mag,
                text(p, "fallStatus"), text(p, "k3Status"), text(p, "doorStatus"),
                true);

        // 终端下挂的传感器：按最新影子刷新各自的读数/时间。
        // 失败不能影响影子与告警主链路 —— 传感器清单是展示层的东西。
        try {
            sensorService.syncFromShadow(deviceId);
        } catch (Exception e) {
            log.warn("传感器读数同步失败 deviceId={}：{}", deviceId, e.toString());
        }

        // 收到上报 = 设备在线（开区间 / 解除离线告警）。
        // 放在最前面：它是「恢复」语义，后面的阈值判定失败也不能把它吞掉。
        try {
            deviceOnlineJob.onReport(deviceId);
        } catch (Exception e) {
            log.warn("在线区间维护失败 deviceId={}：{}", deviceId, e.toString());
        }

        // 活动统计：只在「无人 → 有人」的翻转时计一次。
        // 不能按采样计 —— 固件 10 秒一报，按采样算会把活动次数放大 6 倍。
        if (presence != null) {
            String prev = lastPresence.put(deviceId, presence.toUpperCase());
            boolean rising = "ON".equalsIgnoreCase(presence) && !"ON".equalsIgnoreCase(prev == null ? "" : prev);
            if (rising) {
                try {
                    activityRepo.recordActivity(deviceId);
                } catch (Exception e) {
                    // 统计失败绝不能影响主链路（影子已经写成功了）
                    log.warn("活动统计写入失败 deviceId={}：{}", deviceId, e.toString());
                }
            }
        }

        // 环境阈值判定：温度双端 / 湿度 / 可燃气，超限即建告警（App 会整屏弹出）
        try {
            evaluateEnv(deviceId, p);
        } catch (Exception e) {
            // 阈值判定失败绝不能影响主链路（影子已经写成功了）
            log.warn("环境阈值判定失败 deviceId={}：{}", deviceId, e.toString());
        }

        // 节流在 AlertNotifyService 里（两条上报链路共用一份），这里直接推
        notify.shadowUpdated(deviceId);
    }

    // ---------------- 环境阈值（服务端独立判定） ----------------

    /**
     * 按 {@code anjuhe.alert.*} 判定温度（双端）/ 湿度 / 可燃气，超限即建告警。
     *
     * <p><b>为什么不只靠固件的 env 告警</b>：
     * <ul>
     *   <li>固件只在「穿越阈值那一刻」发一条 {@code messages/up}，平台侧丢了服务端就永远不知道；</li>
     *   <li>固件有延时确认，现场把温度加热到 40℃ 后要等它自己判完；服务端每拍（10 秒）即时判更快；</li>
     *   <li>阈值只改 {@code anjuhe.alert.*} 就能生效，不必重烧固件。</li>
     * </ul>
     *
     * <p><b>两条来路互不覆盖</b>：服务端只增删 {@code source='SERVER'} 的记录，
     * 固件那条仍由它自己的 ON/OFF 管（{@link AlertRepo#closeByTypeAndSource}）。
     *
     * <p><b>属性是可变集合</b>（{@code accelMag<0} 那拍整组不报），所以只有本拍真报了的字段
     * 才参与判定。一项都没报就什么都不做 —— 不能因为"没读数"就判定正常并把告警关掉。
     */
    private void evaluateEnv(String deviceId, JsonNode p) {
        BigDecimal t = bd(p, "temperature");
        BigDecimal h = bd(p, "humidity");
        BigDecimal g = bd(p, "gas");

        // 家属在 App 设的阈值优先于 application.yml 默认值。
        // 下发通道可能不可用（设备离线 / IoTDA 侧异常），但云端判定不该跟着失效——
        // 否则 App 写 40℃、告警仍按 35℃ 判，家属会以为设置没生效。
        BigDecimal gLimit = limit(deviceId, "gas");
        BigDecimal tLimit = limit(deviceId, "temp");
        BigDecimal hLimit = limit(deviceId, "humi");
        BigDecimal gGas = gLimit != null ? gLimit : gasHigh;
        BigDecimal tHigh = tLimit != null ? tLimit : tempHighC;
        BigDecimal hHigh = hLimit != null ? hLimit : humiHighPct;

        // ---- 可燃气：MQ-2 广谱，烟雾与可燃气物理上分不开，合成一条（§8.14）----
        if (g != null) {
            boolean over = g.compareTo(gGas) > 0;
            List<String> hits = new ArrayList<>();
            if (over) {
                hits.add("gas " + plain(g) + " ppm > " + plain(gGas) + " ppm");
                lastGasOverMs.put(deviceId, System.currentTimeMillis());
            }
            // 改判判据用「这一拍超限」或「近 3 分钟内有超限采样」——
            // 只看这一拍会漏：固件判定与 10 秒一次的属性上报不同步，
            // 等 env 到达时读数往往已经回落（实测 gas 已从 655 掉到 11）。
            Long overAt = lastGasOverMs.get(deviceId);
            boolean gasRecent = over || (overAt != null
                    && System.currentTimeMillis() - overAt <= ENV_CAUSE_WINDOW_MS);
            if (gasRecent) {
                try {
                    int retyped = alertRepo.retypeEnvToGas(deviceId, 300);
                    if (retyped > 0) {
                        log.info("可燃气超标，把 {} 条 env 告警改判为 GAS_SMOKE：{}", retyped, deviceId);
                    }
                } catch (Exception e) {
                    log.warn("env 改判失败 deviceId={}：{}", deviceId, e.toString());
                }
            }
            applyThresholdAlert(deviceId, "GAS_SMOKE", over, hits, t, h, g);
        }

        // ---- 温度（双端）+ 湿度 ----
        if (t != null || h != null) {
            List<String> hits = new ArrayList<>();
            if (t != null && t.compareTo(tHigh) > 0) {
                hits.add("temperature " + plain(t) + "℃ > " + plain(tHigh) + "℃");
            }
            if (t != null && t.compareTo(tempLowC) < 0) {
                hits.add("temperature " + plain(t) + "℃ < " + plain(tempLowC) + "℃");
            }
            if (h != null && h.compareTo(hHigh) > 0) {
                hits.add("humidity " + plain(h) + "%RH > " + plain(hHigh) + "%RH");
            }
            applyThresholdAlert(deviceId, "ENV_ABNORMAL", !hits.isEmpty(), hits, t, h, g);
        }
    }

    /**
     * 取该设备家属设定的阈值；没设过、查询失败都返回 null（调用方回落 application.yml 默认值）。
     *
     * <p>10 秒一条上报，这是主键查询，开销可以忽略；不做缓存是为了"改完立刻生效"，
     * 不然改阈值后还要等缓存过期才判得准，现场演示会被当成没生效。
     */
    private BigDecimal limit(String deviceId, String kind) {
        try {
            ThresholdRepo.Row row = thresholdRepo.find(deviceId);
            if (row == null) {
                return null;
            }
            return switch (kind) {
                case "temp" -> row.tempHigh();
                case "humi" -> row.humiHigh();
                case "gas" -> row.gasHigh();
                default -> null;
            };
        } catch (Exception e) {
            log.warn("读设备阈值失败，回落配置默认值 deviceId={}：{}", deviceId, e.toString());
            return null;
        }
    }

    private void applyThresholdAlert(String deviceId, String type, boolean tripped, List<String> hits,
                                     BigDecimal temp, BigDecimal humi, BigDecimal gas) {
        if (tripped) {
            // 幂等：同类型已有未闭环（不管来自固件还是服务端），一律不重复建
            if (alertRepo.countOpen(deviceId, type) > 0) {
                return;
            }
            ObjectNode ev = json.createObjectNode();
            ev.put("rule", "ENV_THRESHOLD");
            var arr = ev.putArray("hits");
            for (String s : hits) {
                arr.add(s);
            }
            if (temp != null) {
                ev.put("temperature", temp);
            }
            if (humi != null) {
                ev.put("humidity", humi);
            }
            if (gas != null) {
                ev.put("gas", gas);
            }

            // seq 用库内 MAX+1：固件的 seq 每次上电从 1 重来，共用一个号段迟早撞 UNIQUE
            int seq = alertRepo.nextSeq(deviceId);
            long id;
            try {
                id = alertRepo.insertAlert(deviceId, seq, type, 3, "ALERTING", "SERVER",
                        ev.toString(), TimeUtil.nowUtc());
            } catch (DuplicateKeyException e) {
                log.debug("阈值告警 seq={} 撞键，跳过。deviceId={}", seq, deviceId);
                return;
            }
            deviceRepo.setHomeLevel(deviceId, 2, type);
            log.info("阈值告警 {} type={} seq={} 依据={}", deviceId, type, seq, hits);
            notify.alertCreated(deviceId, type, id, 3);
        } else {
            // 读数回落同样只是「现场解除」，不是「已处置」—— 与固件 OFF 走同一套语义
            int marked = alertRepo.markDeviceClearedBySource(deviceId, type, "SERVER");
            if (marked == 0) {
                // 没有服务端判定的未闭环告警：直接返回。
                // 这个分支每 10 秒就会执行一次，如果无条件去改 home_status，
                // 会把「跌倒 / 求助」这类真实告警的级别每拍拉低一次（实测很容易踩）。
                return;
            }
            log.info("读数恢复 {} type={}，标记服务端判定 {} 条（仍待处置）", deviceId, type, marked);
            notify.alertDeviceCleared(deviceId, type);
            if (alertRepo.countOpenAny(deviceId) > 0) {
                deviceRepo.setHomeLevel(deviceId, 1, "AWAITING_REVIEW");
            } else {
                deviceRepo.setHomeLevel(deviceId, 0, "ALL_CLEAR");
            }
        }
    }

    // ---------------- 告警 ----------------

    /** 处理 messages/up 的告警内容；包可见是为了能直接回归测试（见 LateAlertPushTest）。 */
    void applyAlarm(String deviceId, JsonNode c) {
        String state = c.path("alarmState").asText("");
        String raw = c.path("alarmType").asText("");
        String cause = c.path("cause").asText("");
        String type = resolveType(raw, cause);
        if (type == null) {
            log.warn("未知 alarmType={}，已忽略", c.path("alarmType").asText(""));
            return;
        }
        // 环境异常也按最高级别：温 / 湿度超限与可燃气一样要能在 App 整屏弹出。
        // 之前 ENV_ABNORMAL 给的是 2，而 App 的 shouldTakeover 只认 level 3，所以「温度超标不弹窗」。
        int level = 3;

        if ("ON".equalsIgnoreCase(state)) {
            if (alertRepo.countOpen(deviceId, type) > 0) {
                // 同类型已有未闭环告警：可能是老人「取消之后又重新按了一次 K3」。
                // 幂等不能变成"再也不管" —— 要清掉 device_cleared_at，
                // 让它重新回到「现场告警中」，App 收到 reopen 才会重新拉起整屏。
                int reopened = alertRepo.reopenDevice(deviceId, type);
                if (reopened > 0) {
                    log.info("设备重新触发 {} type={}，已取消解除标记", deviceId, type);
                    deviceRepo.setHomeLevel(deviceId, 2, type);
                    notify.alertReopened(deviceId, type);
                }
                return;   // 幂等：同类型已有未闭环告警，不重复建
            }
            int seq = c.path("seq").asInt(0);
            LocalDateTime at = parseEventTime(c.path("eventTime").asText(null));
            long id = saveDeviceAlert(deviceId, type, level, seq, evidence(c, cause), at);
            if (id < 0) {
                // 同类型、同时刻的事件已经入过库：这是设备重发，不是新告警
                log.info("重复设备告警（同类型同时刻已存在）deviceId={} type={} seq={} at={}",
                        deviceId, type, seq, at);
                return;
            }
            deviceRepo.setHomeLevel(deviceId, level >= 3 ? 2 : 1, type);
            log.info("设备告警 {} type={} seq={} eventTime={}", deviceId, type, seq, at);

            // 补报 / 迟到事件：只入历史，不再整屏弹。
            // 设备断网半小时后补传一条跌倒，家属现在被吓一跳没有意义 —— 列表里能看到即可。
            long lagSec = Duration.between(at, TimeUtil.nowUtc()).getSeconds();
            if (lagSec > PUSH_MAX_LAG_SEC) {
                log.info("迟到告警只入库不推送：deviceId={} type={} 延迟 {}s", deviceId, type, lagSec);
            } else {
                notify.alertCreated(deviceId, type, id, level);
            }

        } else if ("OFF".equalsIgnoreCase(state)) {
            // ⚠️ 设备端解除 ≠ 已处置。
            // 老人按 K3 取消、或环境回落，说明的是「现场不再危险」，不等于「有人处理过」——
            // 家属可能压根不知道刚才响过。撤销权归现场（§8.5），处置记录归监护人，
            // 所以这里只写 device_cleared_at，事件继续留在「待处置」。
            int marked = alertRepo.markDeviceCleared(deviceId, type);
            // 固件的 env 是**合并**告警，同一条记录可能在两次上报之间被改判过类型
            // （ENV_ABNORMAL → GAS_SMOKE），所以 OFF 必须把两者都标记，
            // 否则会漏标 → 卡片永远显示「现场告警中」。
            if ("env".equals(raw)) {
                marked += alertRepo.markDeviceCleared(deviceId, "ENV_ABNORMAL");
                marked += alertRepo.markDeviceCleared(deviceId, "GAS_SMOKE");
            }
            if (marked == 0) {
                // 没有可标记的：重复的 OFF、或这条早已被家属处置过。
                // 不能继续往下走 —— 否则每来一个 OFF 都会重算首页级别，
                // 可能把另一条真实告警（比如跌倒）的级别一起拉低。
                return;
            }
            log.info("设备端解除 {} type={}，标记 {} 条（仍待处置，等家属确认）", deviceId, type, marked);
            notify.alertDeviceCleared(deviceId, type);
            // 现场不危险了：首页从「紧急」降到「有待确认」；全部处置完才回到 0
            if (alertRepo.countOpenAny(deviceId) > 0) {
                deviceRepo.setHomeLevel(deviceId, 1, "AWAITING_REVIEW");
            } else {
                deviceRepo.setHomeLevel(deviceId, 0, "ALL_CLEAR");
            }
        }
    }

    /**
     * 设备告警入库（seq 撞车时重新编号）。
     *
     * <p><b>为什么不能撞了就丢</b>：固件的 {@code seq} 是「上电后从 0 开始」的，
     * 设备每次重启/重连都从 1 重新计数，而 {@code alert_event} 的
     * {@code UNIQUE(device_id, seq)} 是全生命周期的。于是重启后的每一条设备告警
     * 都会撞上历史行，被当成「补报重发」静默丢弃 —— 表现就是「设备在线了，
     * 但跌倒/求助一直没到 App」。
     *
     * <p>现在的判据：撞车后先按 {@code (device_id, alert_type, triggered_at)}
     * 判断是不是同一条事件的重发；是则返回 -1，不是则用服务端号段
     * （{@link AlertRepo#nextSeq}）重新编号入库，内容与事件时间保持原样。
     *
     * @return 新行 id；-1 表示同类型同时刻的事件已存在（真重复）
     */
    long saveDeviceAlert(String deviceId, String type, int level, int seq,
                         String evidence, LocalDateTime at) {
        try {
            return alertRepo.insertAlert(deviceId, seq, type, level, "ALERTING", "DEVICE", evidence, at);
        } catch (DuplicateKeyException e) {
            if (alertRepo.existsEvent(deviceId, type, at)) {
                return -1;
            }
            int renumbered = alertRepo.nextSeq(deviceId);
            long id = alertRepo.insertAlert(deviceId, renumbered, type, level, "ALERTING", "DEVICE",
                    evidence, at);
            log.warn("设备 seq 冲突（seq={} 已被历史行占用），事件不同，重新编号 seq={}："
                            + "deviceId={} type={} at={}",
                    seq, renumbered, deviceId, type, at);
            return id;
        }
    }

    /**
     * 固件现在会把「哪一项超了」一起报上来（`cause`：gas / temp / humi），
     * 直接映射即可，**不再拿设备影子去猜**。
     *
     * <p>为什么以前必须猜：固件只发 `alarmType=env`（合并告警），
     * 而属性上报 10 秒一次，峰值常落在两次上报之间 ——
     * 实测固件报 env 时服务端读到的 gas 已从 655 回落到 11，
     * 于是「可燃气超标」被显示成「环境异常」，温度/可燃气根本分不出来。
     *
     * <p>`cause` 为空（老固件）时退回旧规则：env 一律先记 `ENV_ABNORMAL`，
     * 后续由 {@link #evaluateEnv} 按采样窗口改判。
     */
    private String resolveType(String raw, String cause) {
        return switch (raw) {
            case "fall" -> "FALL";
            case "sos" -> "SOS";
            case "env" -> "gas".equalsIgnoreCase(cause) ? "GAS_SMOKE" : "ENV_ABNORMAL";
            default -> null;
        };
    }

    private LocalDateTime parseEventTime(String raw) {
        if (raw == null || raw.isBlank()) {
            // 设备没校上时就不带 eventTime，用接收时间兜底（会让 deliveredLate 判不出来，但不会错时间）
            return TimeUtil.nowUtc();
        }
        try {
            return LocalDateTime.parse(raw, EVENT_TIME);
        } catch (Exception e) {
            log.warn("eventTime 解析失败：{}", raw);
            return TimeUtil.nowUtc();
        }
    }

    private String evidence(JsonNode content, String cause) {
        ObjectNode node = json.createObjectNode();
        node.put("rule", "DEVICE_MESSAGE");
        // 固件上报的「哪一项超了」（gas / temp / humi），App 靠它显示具体名称。
        // 老固件没有这个字段，App 会退化成「环境异常」。
        if (cause != null && !cause.isBlank()) {
            node.put("cause", cause);
        }
        node.set("readings", content.deepCopy());
        return node.toString();
    }

    // ---------------- 工具 ----------------

    /**
     * 在平台转发的 body 里找出真正的告警载荷。
     *
     * <p>判据是 {@code alarmType} 这个字段名 —— 它由固件固定写死
     * （见 {@code iot.c} 的 {@code send_alarm_event_to_mqtt}），
     * 而外层包了几层、字段叫什么由平台决定，随时可能变。
     * 所以这里按内容特征递归找，不依赖任何固定路径。
     *
     * @param depth 递归深度上限，防止异常报文把栈打爆
     * @return 含 alarmType 的对象；找不到返回 null
     */
    private JsonNode findAlarmPayload(JsonNode node, int depth) {
        if (node == null || depth > 4) {
            return null;
        }
        if (node.isObject()) {
            if (node.has("alarmType")) {
                return node;
            }
            for (JsonNode child : node) {
                JsonNode hit = findAlarmPayload(child, depth + 1);
                if (hit != null) {
                    return hit;
                }
            }
        } else if (node.isTextual()) {
            // content 被平台序列化成字符串的情况
            String t = node.asText();
            if (t.startsWith("{")) {
                try {
                    return findAlarmPayload(json.readTree(t), depth + 1);
                } catch (Exception ignored) {
                    // 不是合法 JSON，跳过
                }
            }
        }
        return null;
    }

    /**
     * 找阈值回报（{@code thresholdReport:true} + 三个阈值字段）。
     *
     * <p>与告警一样按内容特征递归找：IoTDA 把 content 平铺还是塞成字符串，
     * 服务端都不该关心；只要固件写死了 {@code thresholdReport} 这个字段名就能认出来。
     */
    private JsonNode findThresholdPayload(JsonNode node, int depth) {
        if (node == null || depth > 4) {
            return null;
        }
        if (node.isObject()) {
            if (node.has("thresholdReport")) {
                return node;
            }
            for (JsonNode child : node) {
                JsonNode hit = findThresholdPayload(child, depth + 1);
                if (hit != null) {
                    return hit;
                }
            }
        } else if (node.isTextual()) {
            String t = node.asText();
            if (t.startsWith("{")) {
                try {
                    return findThresholdPayload(json.readTree(t), depth + 1);
                } catch (Exception ignored) {
                    // 不是合法 JSON
                }
            }
        }
        return null;
    }

    /** 字符串/数字都收，空值给 null（设备只回报部分字段时不把其它项抹成 0） */
    private static BigDecimal decimalOrNull(JsonNode v) {
        if (v.isMissingNode() || v.isNull()) {
            return null;
        }
        try {
            String s = v.asText().trim();
            return s.isEmpty() ? null : new BigDecimal(s);
        } catch (Exception e) {
            return null;
        }
    }

    private static String text(JsonNode node, String field) {
        JsonNode v = node.path(field);
        return v.isMissingNode() || v.isNull() ? null : v.asText();
    }

    private static BigDecimal bd(JsonNode node, String field) {
        JsonNode v = node.path(field);
        if (v.isMissingNode() || v.isNull()) {
            return null;
        }
        if (v.isNumber()) {
            return v.decimalValue();
        }
        try {
            return new BigDecimal(v.asText());
        } catch (Exception e) {
            return null;
        }
    }

    private static String abbreviate(String s) {
        return s.length() <= 400 ? s : s.substring(0, 400) + "...";
    }

    /** 数值去掉无意义的尾零：36.500 打出来是 36.5（evidence 与日志都读这份） */
    private static String plain(BigDecimal v) {
        return v.stripTrailingZeros().toPlainString();
    }
}
