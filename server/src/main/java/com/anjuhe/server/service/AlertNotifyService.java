package com.anjuhe.server.service;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.ws.WsRegistry;

/**
 * 设备事件 → WebSocket 推送的<b>唯一出口</b>。
 *
 * <p>为什么要有这一层：真实上报（{@code IotDaIngestService}）和本地模拟
 * （{@code MockReportService}）原来是各自查一遍绑定、各自拼 JSON 再推，
 * 于是「谁该收到什么」这条规则被抄了两份 —— 加角色过滤时必然漏一处。
 * 现在两条来路都走这里，推送口径只有一份。
 *
 * <p><b>按角色过滤</b>：同一台设备上可能同时有监护人 / 网格员 / 物业，
 * 跌倒告警不能推给只看消防类的物业（FR-11.4 最小必要）。
 * 判据来自 {@link AccessService#canSeeAlertType}，与 REST 接口的过滤同一套，
 * 不会出现「接口看不见、推送却收到了」。
 */
@Service
public class AlertNotifyService {

    private static final Logger log = LoggerFactory.getLogger(AlertNotifyService.class);

    /** shadow.updated 节流：同一设备 5 秒内只推一次（《北向接口设计.md》§10.2） */
    private static final long SHADOW_PUSH_INTERVAL_MS = 5000L;

    private final UserRepo userRepo;
    private final WsRegistry ws;
    private final Map<String, Long> lastShadowPush = new ConcurrentHashMap<>();

    public AlertNotifyService(UserRepo userRepo, WsRegistry ws) {
        this.userRepo = userRepo;
        this.ws = ws;
    }

    /**
     * 影子更新：只带 deviceId 与时间戳，不含读数，全角色可收（REST 侧再做字段裁剪）。
     *
     * <p><b>节流放在这里</b>（5 秒一次，《北向接口设计.md》§10.2），而不是放在上报侧：
     * 真实 AMQP 与本地 mock 是两条来路，各节流一次就会出现「mock 灌数据时不推、
     * 真设备上报时才推」的割裂 —— 演示现场用 mock 会以为推送坏了。
     */
    public void shadowUpdated(String deviceId) {
        long now = System.currentTimeMillis();
        Long last = lastShadowPush.get(deviceId);
        if (last != null && now - last < SHADOW_PUSH_INTERVAL_MS) {
            return;
        }
        lastShadowPush.put(deviceId, now);

        String payload = """
                {"type":"shadow.updated","deviceId":"%s","ts":"%s"}
                """.formatted(deviceId, TimeUtil.nowCn()).trim();
        for (UserRepo.PushTarget t : targets(deviceId)) {
            ws.push(t.userId(), payload);
        }
    }

    /**
     * 上下线（§10.2 的 {@code device.online.changed}）。
     *
     * <p>只给<b>绑定成员</b>推，且<b>不做角色裁剪</b>：设备在不在线是所有角色都要知道的
     * （网格员看不到跌倒告警，但「这户人家的设备掉线了」是他安排上门的依据）。
     *
     * @param lastSeenUtc 最后一次上报时间（UTC 墙钟），用于客户端显示「最后上报 …」
     */
    public void deviceOnlineChanged(String deviceId, boolean online, LocalDateTime lastSeenUtc) {
        String ts = TimeUtil.nowCn().toString();
        String lastSeen = lastSeenUtc == null ? ts : String.valueOf(TimeUtil.toCn(lastSeenUtc));
        String payload = """
                {"type":"device.online.changed","deviceId":"%s","ts":"%s",\
                "payload":{"online":%b,"lastSeenAt":"%s"}}
                """.formatted(deviceId, ts, online, lastSeen).trim();
        int sent = 0;
        for (UserRepo.PushTarget t : targets(deviceId)) {
            ws.push(t.userId(), payload);
            sent++;
        }
        log.info("上下线推送 {} online={} 推送 {} 人", deviceId, online, sent);
    }

    /**
     * 外部传感器读数刷新（{@code sensor.updated}）。
     *
     * <p>只带 {@code sensorKey}，不带走数与在线标记 —— 与 {@link #shadowUpdated} 同一条原则：
     * 推送只告诉客户端「有变化，去拉一次」，读数的可见性由 REST 侧的角色裁剪决定，
     * 不然「网格员不能看跌倒、却能从未裁剪的推送里看出老人在不在家」这类漏洞迟早出现。
     *
     * <p>只推给照护角色（老人 / 监护人）：网格员与物业的设备页是只读的现场视角，
     * 传感器明细不属于他们需要知道的范围（FR-11.4 最小必要）。
     */
    public void sensorUpdated(String deviceId, String sensorKey) {
        String payload = """
                {"type":"sensor.updated","deviceId":"%s","ts":"%s",\
                "payload":{"sensorKey":"%s"}}
                """.formatted(deviceId, TimeUtil.nowCn(), sensorKey).trim();
        for (UserRepo.PushTarget t : targets(deviceId)) {
            if (t.role() == null || !AccessService.CARE_ROLES.contains(t.role())) {
                continue;
            }
            ws.push(t.userId(), payload);
        }
    }

    /** 简报生成完成（§10.2 的 {@code briefing.ready}）：21:00 的 Job 跑完推一条 */    public void briefingReady(String deviceId, LocalDate date, String source) {
        String payload = """
                {"type":"briefing.ready","deviceId":"%s","ts":"%s",\
                "payload":{"date":"%s","source":"%s"}}
                """.formatted(deviceId, TimeUtil.nowCn(), date, source).trim();
        for (UserRepo.PushTarget t : targets(deviceId)) {
            ws.push(t.userId(), payload);
        }
    }

    /** 导出 / 删除工单完成（§10.2 的 {@code data_request.ready}） */
    public void dataRequestReady(String deviceId, String requestId, String status) {
        String payload = """
                {"type":"data_request.ready","deviceId":"%s","ts":"%s",\
                "payload":{"requestId":"%s","status":"%s"}}
                """.formatted(deviceId, TimeUtil.nowCn(), requestId, status).trim();
        for (UserRepo.PushTarget t : targets(deviceId)) {
            ws.push(t.userId(), payload);
        }
    }

    /** 新建告警；返回实际推送人数 */
    public int alertCreated(String deviceId, String alertType, long eventId, int level) {
        return alert(deviceId, alertType, """
                {"type":"alert.created","eventId":%d,"deviceId":"%s","level":%d,"alertType":"%s"}
                """.formatted(eventId, deviceId, level, alertType).trim());
    }

    /** 现场重新触发（老人取消后又按了一次 K3）：清掉解除标记，App 要重新拉起整屏 */
    public void alertReopened(String deviceId, String alertType) {
        alert(deviceId, alertType, """
                {"type":"alert.reopened","deviceId":"%s","alertType":"%s"}
                """.formatted(deviceId, alertType).trim());
    }

    /** 现场解除（读数回落 / 设备 OFF）：只表示不再危险，仍待处置 */
    public void alertDeviceCleared(String deviceId, String alertType) {
        alert(deviceId, alertType, """
                {"type":"alert.device-cleared","deviceId":"%s","alertType":"%s"}
                """.formatted(deviceId, alertType).trim());
    }

    /** 按角色过滤后下发；返回实际推送的人数（日志与排查用） */
    public int alert(String deviceId, String alertType, String payload) {
        List<UserRepo.PushTarget> targets = targets(deviceId);
        int sent = 0;
        for (UserRepo.PushTarget t : targets) {
            if (!AccessService.canSeeAlertType(t.role(), alertType)) {
                log.debug("ws 跳过：userId={} role={} 不可见 {}", t.userId(), t.role(), alertType);
                continue;
            }
            ws.push(t.userId(), payload);
            sent++;
        }
        if (sent == 0 && !targets.isEmpty()) {
            log.info("告警 {} 无可见接收者：{} 名成员均无权查看 {}", deviceId, targets.size(), alertType);
        }
        return sent;
    }

    private List<UserRepo.PushTarget> targets(String deviceId) {
        return userRepo.pushTargets(deviceId);
    }
}
