package com.anjuhe.server.service;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;

import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.CursorUtil;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;

/** 告警列表 / 详情 / ACK / CLEAR / 安全日志 / 活动统计 */
@Service
public class AlertService {

    private final AlertRepo alertRepo;
    private final DeviceRepo deviceRepo;
    private final AccessService access;
    private final ObjectMapper json;

    public AlertService(AlertRepo alertRepo, DeviceRepo deviceRepo, AccessService access, ObjectMapper json) {
        this.alertRepo = alertRepo;
        this.deviceRepo = deviceRepo;
        this.access = access;
        this.json = json;
    }

    // ---------------- 列表 ----------------

    /**
     * 告警列表 —— 游标分页，不用 offset。
     *
     * 为什么必须游标：告警是持续插入的。用 OFFSET 20 翻第二页时，如果这期间
     * 又来了 3 条新告警，第一页的最后 3 条会被重复拉一遍；删数据则相反会漏。
     * 游标锚定「上一行 (received_at, id)」，与总量无关，插入删除都不受影响。
     *
     * 实现细节：向 repo 多要 1 条（size+1），够说明还有下一页，
     * 比额外跑一次 COUNT(*) 便宜得多。
     *
     * 角色收敛在 restrictTypes：网格员/物业只能看自己职责内的类型，
     * 且请求了无权类型时是 403 + 审计，不是静默过滤成空列表。
     */
    public Vo.EventsPage page(long userId, String deviceId, List<String> types, Integer level,
                              String state, String cursor, int limit) {
        UserRepo.BindingRow binding = access.requireMember(userId, deviceId);
        int size = Math.min(Math.max(limit, 1), 50);

        List<String> effectiveTypes = restrictTypes(userId, deviceId, binding.role(), types);

        LocalDateTime cursorTs = null;
        Long cursorId = null;
        if (cursor != null && !cursor.isBlank()) {
            long[] c = CursorUtil.decode(cursor);
            cursorTs = CursorUtil.millisToUtc(c[0]);
            cursorId = c[1];
        }

        List<AlertRepo.AlertRow> rows = alertRepo.page(deviceId, effectiveTypes, level, state,
                cursorTs, cursorId, size + 1);

        String next = null;
        if (rows.size() > size) {
            rows = rows.subList(0, size);
            AlertRepo.AlertRow last = rows.get(rows.size() - 1);
            next = CursorUtil.encode(last.receivedAt(), last.id());
        }

        List<Vo.AlertItem> items = rows.stream()
                .map(r -> new Vo.AlertItem(r.id(), r.type(), r.level(), r.state(), r.source(),
                        summary(r.type()), TimeUtil.toCn(r.triggeredAt()), TimeUtil.toCn(r.receivedAt()),
                        r.deliveredLate(), r.durationSec(),
                        TimeUtil.toCn(r.ackedAt()), TimeUtil.toCn(r.closedAt()), r.clearResult(),
                        TimeUtil.toCn(r.deviceClearedAt()), r.cause()))
                .toList();

        return new Vo.EventsPage(items, next, TimeUtil.nowCn());
    }

    /**
     * 按角色收敛告警类型。
     * 矩阵来自 {@link AccessService#visibleAlertTypes}，与 WebSocket 推送同一套口径 ——
     * 否则会出现「接口看不见、推送却把跌倒告警推给了物业」。
     *
     * <p>拒绝必须走 {@link AccessService#denyAlertType}：既抛 403，也写 authz_audit，
     * 不能在这里直接 throw —— 那样审计表里会看不到这次越权尝试。
     */
    private List<String> restrictTypes(long userId, String deviceId, String role, List<String> requested) {
        Set<String> allowed = AccessService.visibleAlertTypes(role);
        if (allowed == null) {
            return requested;
        }
        if (requested == null || requested.isEmpty()) {
            return new ArrayList<>(allowed);
        }
        List<String> intersection = requested.stream().filter(allowed::contains).toList();
        if (intersection.isEmpty()) {
            access.denyAlertType(userId, role, deviceId);
        }
        return intersection;
    }

    // ---------------- 详情 ----------------

    /**
     * 告警详情：主表字段 + evidence + 处置流水。
     *
     * 顺序很重要：**先按 eventId 反查设备、再校验成员关系**，不能反过来。
     * 如果先信任前端传来的 deviceId，就等于允许"用自己的设备 id 换别人的 eventId"。
     *
     * evidence 解析失败时返回 null 而不是抛错：它只是给家属看的判定依据，
     * 一条脏 JSON 不应该让整个详情页打不开。
     */
    public Vo.AlertDetail detail(long userId, long eventId) {
        String deviceId = alertRepo.deviceOfEvent(eventId);
        if (deviceId == null) {
            throw ApiException.notFound("EVENT_NOT_FOUND", "告警不存在");
        }
        UserRepo.BindingRow binding = access.requireMember(userId, deviceId);

        AlertRepo.AlertRow r = alertRepo.detail(eventId);
        if (r == null) {
            throw ApiException.notFound("EVENT_NOT_FOUND", "告警不存在");
        }
        restrictTypes(userId, deviceId, binding.role(), List.of(r.type()));

        JsonNode evidence = null;
        if (r.evidence() != null && !r.evidence().isBlank()) {
            try {
                evidence = json.readTree(r.evidence());
            } catch (Exception ignored) {
                evidence = null;
            }
        }

        List<Vo.AckItem> acks = alertRepo.acks(eventId).stream()
                .map(a -> new Vo.AckItem(a.action(), a.role(), a.by(), TimeUtil.toCn(a.at())))
                .toList();

        return new Vo.AlertDetail(r.id(), r.type(), r.level(), r.state(), r.source(), summary(r.type()),
                TimeUtil.toCn(r.triggeredAt()), TimeUtil.toCn(r.receivedAt()), r.deliveredLate(),
                evidence, acks, TimeUtil.toCn(r.deviceClearedAt()), r.cause());
    }

    // ---------------- 处置 ----------------

    /** ACK：只表示"我这就联系"，不改事件终态；全角色可用（网格员要能接单） */
    @Transactional
    public Vo.AckResult ack(long userId, long eventId, String note) {
        String deviceId = alertRepo.deviceOfEvent(eventId);
        if (deviceId == null) {
            throw ApiException.notFound("EVENT_NOT_FOUND", "告警不存在");
        }
        UserRepo.BindingRow binding = access.requireMember(userId, deviceId);

        AlertRepo.AlertRow r = alertRepo.detail(eventId);
        if (r == null) {
            throw ApiException.notFound("EVENT_NOT_FOUND", "告警不存在");
        }
        // 知道 eventId 也不能绕过角色的告警类型矩阵（物业只能 ACK 消防事件）
        restrictTypes(userId, deviceId, binding.role(), List.of(r.type()));
        if ("CLEARED".equals(r.state())) {
            // 已闭环：幂等返回，不再改状态
            return new Vo.AckResult("CLEARED", TimeUtil.toCn(r.closedAt()));
        }
        if ("ACKED".equals(r.state())) {
            // 已 ACK 过：幂等返回上次的 ACK 时间。
            // 以前这里会再 INSERT 一条 alert_ack 再 UPDATE 0 行，重复点击/重试就会留多条重复痕迹。
            return new Vo.AckResult("ACKED", TimeUtil.toCn(r.ackedAt()));
        }
        boolean changed = alertRepo.ack(eventId, userId, binding.role(), note) > 0;
        return new Vo.AckResult(changed ? "ACKED" : r.state(), TimeUtil.nowCn());
    }

    /** CLEAR：写处置结果 + 终态 + 安全日志；只有家属/老人能给处置结论 */
    @Transactional
    public Vo.ClearResult clear(long userId, long eventId, String result, String remark) {
        String deviceId = alertRepo.deviceOfEvent(eventId);
        if (deviceId == null) {
            throw ApiException.notFound("EVENT_NOT_FOUND", "告警不存在");
        }
        UserRepo.BindingRow binding = access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);

        if (!Set.of("FALSE_ALARM", "HANDLED_ON_SITE", "HANDLED_REMOTE", "NO_ONE_HOME", "OTHER")
                .contains(result)) {
            throw ApiException.badRequest("INVALID_PARAM", "请选择 5 项处置结果之一");
        }

        AlertRepo.AlertRow r = alertRepo.detail(eventId);
        if ("CLEARED".equals(r.state())) {
            return new Vo.ClearResult("CLEARED", TimeUtil.toCn(r.closedAt()));
        }
        alertRepo.clear(eventId, userId, binding.role(), result, remark,
                summary(r.type()) + " · " + resultText(result));
        // 处置完要把首页状态降下来：否则家属点了「已处置」，首页还是红的
        // （设备端解除只把 level 降到 1，真正归零必须靠人处置）
        if (alertRepo.countOpenAny(deviceId) == 0) {
            deviceRepo.setHomeLevel(deviceId, 0, "ALL_CLEAR");
        }
        return new Vo.ClearResult("CLEARED", TimeUtil.nowCn());
    }

    /**
     * 安全日志（safety_log）：已闭环事件的归档，按 closed_at 游标翻页。
     *
     * 与告警列表的区别：告警列表是"待办 + 历史"，这里是"处置结论"。
     * 只给 ELDER / GUARDIAN 看 —— 网格员不需要知道别人家上次是误报还是真摔。
     */
    public Vo.LogsPage logs(long userId, String deviceId, String cursor, int limit) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        int size = Math.min(Math.max(limit, 1), 50);
        LocalDateTime cursorTs = null;
        Long cursorId = null;
        if (cursor != null && !cursor.isBlank()) {
            long[] c = CursorUtil.decode(cursor);
            cursorTs = CursorUtil.millisToUtc(c[0]);
            cursorId = c[1];
        }
        List<AlertRepo.LogRow> rows = alertRepo.logs(deviceId, cursorTs, cursorId, size + 1);
        String next = null;
        if (rows.size() > size) {
            rows = rows.subList(0, size);
            AlertRepo.LogRow last = rows.get(rows.size() - 1);
            next = CursorUtil.encode(last.closedAt(), last.id());
        }
        List<Vo.LogItem> items = rows.stream()
                .map(r -> new Vo.LogItem(r.id(), r.eventId(), r.type(), r.summary(),
                        TimeUtil.toCn(r.closedAt())))
                .toList();
        return new Vo.LogsPage(items, next);
    }

    // ---------------- 统计 ----------------

    /**
     * 每日活动统计（趋势图数据）。
     *
     * 默认区间是「最近 7 天（含今天）」，日期按 **Asia/Shanghai** 切，
     * 不是 UTC —— 否则北京时间 0~8 点的活动会被算到前一天。
     *
     * hour_dist 在库里是 JSON 字符串（24 个桶），解析失败返回空列表，
     * 让前端画一条空曲线，而不是整页 500。
     */
    public Vo.StatsPage statsDaily(long userId, String deviceId, LocalDate from, LocalDate to) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        LocalDate f = from != null ? from : TimeUtil.todayCn().minusDays(6);
        LocalDate t = to != null ? to : TimeUtil.todayCn();
        if (f.isAfter(t)) {
            throw ApiException.badRequest("INVALID_PARAM", "开始日期不能晚于结束日期");
        }
        List<Vo.StatsItem> items = alertRepo.statsDaily(deviceId, f, t).stream()
                .map(s -> new Vo.StatsItem(s.statDate(), s.activityCount(), hourDist(s.hourDist()),
                        s.firstActive(), s.lastActive(), s.nightWakeups(), s.momChange()))
                .toList();
        return new Vo.StatsPage(f, t, items);
    }

    private List<Integer> hourDist(String raw) {
        if (raw == null || raw.isBlank()) {
            return List.of();
        }
        try {
            return json.readValue(raw, new com.fasterxml.jackson.core.type.TypeReference<List<Integer>>() {
            });
        } catch (Exception e) {
            return List.of();
        }
    }

    // ---------------- 文案 ----------------

    static String summary(String type) {
        return switch (type) {
            case "FALL" -> "检测到跌倒";
            case "SOS" -> "老人按下紧急求助";
            case "GAS_SMOKE" -> "烟雾 / 可燃气体浓度异常";
            case "NO_ACTIVITY" -> "长时间没有活动";
            // 固件的 env 是合并告警，服务端不一定能反推出是哪一项 —— 说「环境异常」而不臆断成温湿度
            case "ENV_ABNORMAL" -> "室内环境异常";
            case "DEVICE_OFFLINE" -> "设备离线";
            case "BASELINE_DRIFT" -> "活动量较基线明显下降";
            default -> "异常事件";
        };
    }

    private String resultText(String result) {
        return switch (result) {
            case "FALSE_ALARM" -> "误报";
            case "HANDLED_ON_SITE" -> "已上门处理";
            case "HANDLED_REMOTE" -> "已远程联系确认";
            case "NO_ONE_HOME" -> "无人在家";
            default -> "其他";
        };
    }
}
