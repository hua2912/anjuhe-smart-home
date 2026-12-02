package com.anjuhe.server.service;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.CareRepo;
import com.anjuhe.server.repo.ConnectivityRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/** AI 简报（FR-10，先模板后 LLM）、基线（FR-6，只读）、知情同意（FR-11.5） */
@Service
public class CareService {

    private final CareRepo careRepo;
    private final AlertRepo alertRepo;
    private final DeviceRepo deviceRepo;
    /** 离线时长从 connectivity_event 累计，不靠「影子时间差」猜 */
    private final ConnectivityRepo connectivityRepo;
    private final AccessService access;
    private final ObjectMapper json;
    /** 有 key 时优先用大模型润色；调用失败自动回落模板 */
    private final LlmBriefingService llm;

    /**
     * 手动生成限流：同一台设备 1 次 / 分钟（《北向接口设计.md》§6.2）。
     * 定时任务走 {@link #generateForDevice}，不经过这里 —— 21:00 那一天必须能生成，
     * 不能被「用户刚手动点过」挡住。
     */
    private static final long GENERATE_MIN_INTERVAL_MS = 60_000L;
    private final Map<String, Long> lastManualGenerate = new ConcurrentHashMap<>();

    public CareService(CareRepo careRepo, AlertRepo alertRepo, DeviceRepo deviceRepo,
                       ConnectivityRepo connectivityRepo, AccessService access, ObjectMapper json,
                       LlmBriefingService llm) {
        this.careRepo = careRepo;
        this.alertRepo = alertRepo;
        this.deviceRepo = deviceRepo;
        this.connectivityRepo = connectivityRepo;
        this.access = access;
        this.json = json;
        this.llm = llm;
    }
    // ---------------- 简报 ----------------

    /**
     * 读某天的简报；date 传 null 表示"最近一份"。
     *
     * 没生成时返回 **404 BRIEFING_NOT_READY**，不是空 200：
     * 空正文配 200 会让 App 显示一张空白卡片，用户以为坏了；
     * 404 + 明确文案才能让前端区分"还没生成"和"生成失败"。
     */
    public Vo.Briefing briefing(long userId, String deviceId, LocalDate date) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        CareRepo.BriefingRow row = (date == null)
                ? careRepo.latestBriefing(deviceId)
                : careRepo.briefing(deviceId, date);
        if (row == null) {
            throw ApiException.notFound("BRIEFING_NOT_READY",
                    date == null ? "还没有生成过简报" : date + " 的简报还没生成（每日 21:00 生成）");
        }
        return toBriefing(row);
    }

    /**
     * 手动触发：答辩现场演示用。先落模板版，LLM 版等有 key 再接（FR-10.6）。
     *
     * <p>与 {@link #generateForDevice} 的区别只有鉴权 —— 定时任务没有用户上下文，
     * 但两者的<b>生成逻辑必须同一份</b>，否则手动生成的和 21:00 自动生成的正文会不一样。
     */
    @Transactional
    public Vo.Briefing generate(long userId, String deviceId, LocalDate date) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        long now = System.currentTimeMillis();
        Long last = lastManualGenerate.get(deviceId);
        if (last != null && now - last < GENERATE_MIN_INTERVAL_MS) {
            long waitSec = (GENERATE_MIN_INTERVAL_MS - (now - last)) / 1000 + 1;
            throw ApiException.tooMany("RATE_LIMITED", "简报生成太频繁，请 " + waitSec + " 秒后再试");
        }
        lastManualGenerate.put(deviceId, now);
        return generateForDevice(deviceId, date != null ? date : TimeUtil.todayCn());
    }

    /**
     * 无鉴权的生成入口：给 21:00 的定时任务用（{@code BriefingJob}）。
     * <b>不要给 Controller 直接调用</b> —— 那样任何人都能给别人家生成简报。
     */
    @Transactional
    public Vo.Briefing generateForDevice(String deviceId, LocalDate date) {
        LocalDate d = date != null ? date : TimeUtil.todayCn();

        CareRepo.DailyRow daily = careRepo.daily(deviceId, d);
        LocalDateTime from = d.atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime();
        LocalDateTime to = d.plusDays(1).atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime();
        int alertCount = alertRepo.countAlerts(deviceId, from, to);

        ObjectNode metrics = json.createObjectNode();
        metrics.put("alertCount", alertCount);
        String text;
        String source;

        // 离线时长：由 connectivity_event 里落在这一天的区间累计（DeviceOnlineJob 维护）。
        // 不能用「现在 - 最后上报时间」—— 一次断电 + 补报会算出好几个小时的假离线。
        int offlineMinutes = (int) (connectivityRepo.offlineSecondsSince(deviceId, from) / 60);

        // 告警按类型分组：正文里说清「哪一类」比只说「N 条」有用得多
        Map<String, Integer> byType = alertRepo.countByType(deviceId, from, to);

        // 基线偏差提前算：模板正文与大模型提示词要用同一个数，不能两处各查一次
        Integer baselinePct = null;
        CareRepo.BaselineRow bRow = careRepo.baseline(deviceId);
        if (bRow != null && bRow.baselineValue() != null && bRow.deltaPct() != null
                && !"WARMUP".equals(bRow.phase())) {
            baselinePct = bRow.deltaPct().multiply(java.math.BigDecimal.valueOf(100))
                    .setScale(0, java.math.RoundingMode.HALF_UP).intValue();
        }

        if (daily == null) {
            source = "insufficient";
            metrics.put("activityCount", 0);
            metrics.put("offlineMinutes", offlineMinutes);
            StringBuilder sb = new StringBuilder();
            sb.append("今天还没有足够的活动数据，暂时无法判断老人的作息是否正常。");
            sb.append("常见原因是设备刚上电、家中长时间无人，或者设备与网络断开。");
            if (offlineMinutes > 0) {
                sb.append("设备今天累计离线 ").append(offlineMinutes)
                        .append(" 分钟，这段时间没有读数。");
            }
            if (alertCount > 0) {
                sb.append("不过今天仍收到 ").append(alertCount).append(" 条异常提醒，建议先回看这几条。");
            }
            sb.append("建议先确认设备在线、指示灯正常；如果老人独自在家且长时间没有活动，")
                    .append("请直接电话联系确认安全。数据补齐后可以重新生成本日简报。");
            text = sb.toString();
        } else {
            source = "template";
            metrics.put("activityCount", daily.activityCount());
            metrics.put("firstActive", daily.firstActive());
            metrics.put("lastActive", daily.lastActive());
            metrics.put("nightWakeups", daily.nightWakeups());
            metrics.put("offlineMinutes", offlineMinutes);

            StringBuilder sb = new StringBuilder();
            sb.append("这是根据今天的活动与提醒自动生成的一份照护记录，用来帮您快速了解老人今天的作息。");
            sb.append("今天整体").append(alertCount == 0 ? "平稳" : "出现过异常提醒").append("。");
            sb.append("全天共记录到活动 ").append(daily.activityCount()).append(" 次");
            if (daily.firstActive() != null && daily.lastActive() != null) {
                // 库里是 HH:mm:ss，正文里带秒会显得像日志，截到分钟
                sb.append("，最早 ").append(hhmm(daily.firstActive()))
                        .append("，最晚 ").append(hhmm(daily.lastActive()));
            }
            sb.append("。");
            if (daily.nightWakeups() > 0) {
                sb.append("夜间起身 ").append(daily.nightWakeups()).append(" 次。");
            }
            if (alertCount > 0) {
                sb.append("共收到 ").append(alertCount).append(" 条异常提醒")
                        .append(topTypes(byType))
                        .append("，建议抽空回看处理结果，确认家里已经没事。");
            } else {
                sb.append("今天没有需要紧急处理的异常。");
            }
            if (offlineMinutes > 0) {
                // 离线要说清楚：家属看到「今天离线 47 分钟」会想到是不是拔了电源，
                // 不说则会误以为监测一直有效
                sb.append("设备今天累计离线 ").append(offlineMinutes)
                        .append(" 分钟，这段时间没有读数，建议确认电源与网络是否正常。");
            }
            // 基线对比只在真正有基线时出现：WARMUP 阶段拿它去比会误导
            if (baselinePct != null) {
                if (baselinePct >= 10) {
                    sb.append("活动量比最近学到的日常水平高 ").append(baselinePct).append("%。");
                } else if (baselinePct <= -10) {
                    sb.append("活动量比最近学到的日常水平低 ").append(Math.abs(baselinePct)).append("%。");
                } else {
                    sb.append("活动量与最近学到的日常水平接近。");
                }
            }
            if (alertCount == 0 && offlineMinutes == 0) {
                sb.append("今天没有需要特别处理的情况，保持现在的节奏就好。");
            }
            sb.append("如需核对，可以在「预警」里查看当天的事件明细。");
            text = sb.toString();

            /*
             * 有 key 就先用大模型重写这段正文；失败/超时/内容不合规都返回 null，
             * 保留上面的模板文本，source 也保持 template —— 家属永远能看到一份完整简报，
             * 只是来源徽标不同。
             *
             * 只传聚合事实：不传姓名/住址/电话/原始读数（提示词里也禁止推测疾病）。
             */
            if (llm.available()) {
                String ai = llm.compose(new LlmBriefingService.Facts(
                        daily.activityCount(), hhmm(daily.firstActive()), hhmm(daily.lastActive()),
                        daily.nightWakeups(), alertCount, byType, offlineMinutes, baselinePct));
                if (ai != null) {
                    text = ai;
                    source = "llm";
                    metrics.put("llmModel", llm.modelName());
                }
            }
        }

        careRepo.upsertBriefing(deviceId, d, source, metrics.toString(), text);
        CareRepo.BriefingRow saved = careRepo.briefing(deviceId, d);
        return toBriefing(saved);
    }

    /**
     * 最近 N 天的简报列表（§6.1 的列表形态，App 历史页用）。
     * 一次查询就能把 3 天变成 30 天，不用客户端按天循环打 30 次接口。
     */
    public Vo.BriefingPage listBriefings(long userId, String deviceId, int limit) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        int n = Math.max(1, Math.min(limit, 60));   // 上限 60：再多也没人翻，白耗 IO
        List<Vo.Briefing> items = new ArrayList<>();
        for (CareRepo.BriefingRow row : careRepo.recentBriefings(deviceId, n)) {
            items.add(toBriefing(row));
        }
        return new Vo.BriefingPage(items);
    }

    /** 「，其中温度异常 1 条、环境异常 2 条」；最多列两类，避免正文变流水账 */
    private String topTypes(Map<String, Integer> byType) {
        if (byType == null || byType.isEmpty()) {
            return "";
        }
        List<Map.Entry<String, Integer>> list = new ArrayList<>(byType.entrySet());
        list.sort((a, b) -> Integer.compare(
                b.getValue() == null ? 0 : b.getValue(),
                a.getValue() == null ? 0 : a.getValue()));
        StringBuilder sb = new StringBuilder();
        int n = 0;
        for (Map.Entry<String, Integer> e : list) {
            int v = e.getValue() == null ? 0 : e.getValue();
            if (v <= 0) {
                continue;
            }
            sb.append(n == 0 ? "，其中" : "、").append(label(e.getKey()))
                    .append(" ").append(v).append(" 条");
            n++;
            if (n >= 2) {
                break;
            }
        }
        return sb.toString();
    }

    /** HH:mm:ss → HH:mm；null 原样返回 */
    private static String hhmm(String t) {
        return t == null || t.length() < 5 ? t : t.substring(0, 5);
    }

    private String label(String type) {
        return switch (type) {
            case "FALL" -> "跌倒";
            case "SOS" -> "紧急求助";
            case "GAS_SMOKE" -> "烟雾或可燃气体";
            case "ENV_ABNORMAL" -> "环境异常";
            case "DEVICE_OFFLINE" -> "设备离线";
            case "NO_ACTIVITY" -> "长时间无活动";
            case "BASELINE_DRIFT" -> "活动量下降";
            default -> "其他异常";
        };
    }

    private Vo.Briefing toBriefing(CareRepo.BriefingRow row) {
        JsonNode metrics = null;
        if (row.metrics() != null) {
            try {
                metrics = json.readTree(row.metrics());
            } catch (Exception ignored) {
                metrics = null;
            }
        }
        return new Vo.Briefing(row.statDate(), row.source(), metrics, row.text(),
                TimeUtil.toCn(row.generatedAt()));
    }

    // ---------------- 基线（只读，无切换接口 §8.8） ----------------

    public Vo.Baseline baseline(long userId, String deviceId) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        CareRepo.BaselineRow b = careRepo.baseline(deviceId);
        if (b == null) {
            // 还没建过基线记录：按 FR-6 居家档 7 天给一个「刚开始」的状态，起点就是今天
            return new Vo.Baseline("WARMUP", new Vo.Warmup(TimeUtil.todayCn(), 7, 0),
                    new Vo.BaselineCurrent(null, null), new Vo.Drift(false, null),
                    "基线由系统自动学习，无开关可切换");
        }
        int elapsed = b.warmupStart() == null ? 0
                : (int) java.time.temporal.ChronoUnit.DAYS.between(b.warmupStart(), TimeUtil.todayCn());
        return new Vo.Baseline(b.phase(),
                new Vo.Warmup(b.warmupStart(), b.warmupDays(), Math.max(elapsed, 0)),
                new Vo.BaselineCurrent(b.baselineValue(), TimeUtil.toCn(b.lastUpdateAt())),
                new Vo.Drift(b.driftFlag(), b.deltaPct()),
                "基线由系统自动学习，无开关可切换");
    }

    // ---------------- 访问记录 ----------------

    /** 「谁看过我家数据」：App 的隐私页直接读这里，不再用客户端写死的示例 */
    public Vo.AccessLogPage accessLogs(long userId, String deviceId) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        List<Vo.AccessLogItem> items = careRepo.accessLogs(deviceId, 50).stream()
                .map(a -> new Vo.AccessLogItem(a.role(), a.actor(), a.method(), a.api(),
                        "DENY".equals(a.result()), TimeUtil.toCn(a.at())))
                .toList();
        return new Vo.AccessLogPage(items);
    }

    // ---------------- 知情同意 ----------------

    public Vo.ConsentPage consents(long userId, String deviceId) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        List<Vo.ConsentItem> items = careRepo.consents(deviceId).stream()
                .map(c -> new Vo.ConsentItem(c.subject(), c.action(), c.method(),
                        c.confirmedBy(), TimeUtil.toCn(c.createdAt())))
                .toList();
        return new Vo.ConsentPage(items);
    }

    /** 撤回 = 新增一行 WITHDRAW，不改旧行；随后把家的状态置「监测受限」 */
    @Transactional
    public void submitConsent(long userId, String deviceId, Dto.ConsentReq req) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);

        String subject = req.subject().toUpperCase();
        String action = req.action().toUpperCase();
        String method = req.method().toUpperCase();
        if (!Set.of("ELDER", "GUARDIAN").contains(subject)) {
            throw ApiException.badRequest("INVALID_PARAM", "同意主体只能是 ELDER 或 GUARDIAN");
        }
        if (!Set.of("GRANT", "WITHDRAW").contains(action)) {
            throw ApiException.badRequest("INVALID_PARAM", "只能是 GRANT 或 WITHDRAW");
        }
        if (!Set.of("APP", "FIELD").contains(method)) {
            throw ApiException.badRequest("INVALID_PARAM", "确认方式只能是 APP 或 FIELD");
        }

        careRepo.insertConsent(deviceId, subject, userId, action, method, userId);

        if ("WITHDRAW".equals(action)) {
            deviceRepo.setHomeLevel(deviceId, 3, "CONSENT_WITHDRAWN");
        } else if (careRepo.monitoringEnabled(deviceId)) {
            deviceRepo.setHomeLevel(deviceId, 0, "ALL_CLEAR");
        }
    }
}
