package com.anjuhe.server.job;

import java.time.Duration;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.time.ZonedDateTime;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.SensorRepo;
import com.anjuhe.server.service.AlertNotifyService;

/**
 * 长时间无活动判定（外部独立人体传感器）。
 *
 * <h3>为什么需要它</h3>
 * 板载 PIR 只做「门开昏迷」的现场判定，覆盖不到卧室、卫生间。
 * 外部传感器 10 秒一次把「有人 / 无人」推到服务端，服务端就有条件判
 * 「这户人家一直有人在动，但已经 N 分钟完全没动静」—— 这是 FR-4 的落地，
 * 也是外部传感器唯一参与告警的地方。
 *
 * <h3>判定口径（三条，缺一条都不报）</h3>
 * <ol>
 *   <li><b>传感器在线</b>：{@code last_seen_at} 在 90 秒内。离线不是"没人动"，
 *       是"不知道"—— 把不知道当成没动，会天天误报（离线本身另有 DEVICE_OFFLINE 管）；</li>
 *   <li><b>见过人</b>：{@code last_active_at} 非空。刚装上的传感器还没测到过活动，
 *       不能直接开始倒计时；</li>
 *   <li><b>只在日间判</b>：计时起点取 {@code max(最近一次活动, 当天 07:00)}。
 *       夜里睡觉本来就是连着一动不动，按墙钟算必然天天凌晨报警。
 *       "夜里出事到早上"这种情况仍然能在上午被判出来（起点被夹到 7 点）。</li>
 * </ol>
 *
 * <h3>已知边界（写在代码里，别当它不存在）</h3>
 * <ul>
 *   <li><b>分不出「外出」和「在家不动」</b>：家里没人时传感器同样安静，
 *       长于阈值的出门就会误报。真正的解法是"外出模式"或门磁+人员归家判定，
 *       本期没做，家属在 App 里看到时按「无人在家」处置即可；</li>
 *   <li>只认 EXT 的 PRESENCE：板载 PIR 不参与，避免同一次事件被两条链路各报一遍。</li>
 * </ul>
 *
 * <p>告警类型用既有的 {@code NO_ACTIVITY}（§8.13 的 7 类之一），不新造枚举 ——
 * App、周报、简报、角色可见性四处都已经按这个类型写好了映射。
 */
@Component
public class InactivityJob {

    private static final Logger log = LoggerFactory.getLogger(InactivityJob.class);

    private static final String TYPE = "NO_ACTIVITY";
    /**
     * 3 级：与跌倒同级，App 会整屏拉起。
     *
     * <p>定这么高是因为「一直有人在动，突然几个小时完全不动」最可能的解释就是出事了，
     * 而漏报的代价远大于打扰。优先级仍低于跌倒 / 求助（那两类有自己的现场声光与撤销流程）。
     */
    private static final int LEVEL = 3;
    private static final String SOURCE = "SERVER";

    private final SensorRepo sensorRepo;
    private final AlertRepo alertRepo;
    private final DeviceRepo deviceRepo;
    private final AlertNotifyService notify;

    /** 连续多久完全没活动算异常（分钟）；真实建议 240（日间 4 小时） */
    private final int minutes;
    private final int dayBeginHour;
    private final int dayEndHour;
    private final int offlineTimeoutSec;

    public InactivityJob(SensorRepo sensorRepo, AlertRepo alertRepo, DeviceRepo deviceRepo,
                         AlertNotifyService notify,
                         @Value("${anjuhe.inactivity.minutes:240}") int minutes,
                         @Value("${anjuhe.inactivity.day-begin-hour:7}") int dayBeginHour,
                         @Value("${anjuhe.inactivity.day-end-hour:22}") int dayEndHour,
                         @Value("${anjuhe.device.offline-timeout-sec:90}") int offlineTimeoutSec) {
        this.sensorRepo = sensorRepo;
        this.alertRepo = alertRepo;
        this.deviceRepo = deviceRepo;
        this.notify = notify;
        this.minutes = minutes;
        this.dayBeginHour = dayBeginHour;
        this.dayEndHour = dayEndHour;
        this.offlineTimeoutSec = offlineTimeoutSec;
        log.info("无活动判定 Job 已装配：阈值 {} 分钟，日间 {}:00~{}:00（Asia/Shanghai）",
                minutes, dayBeginHour, dayEndHour);
    }

    /** 一分钟一次：判定窗口是小时级，扫太勤没有意义，只会多打日志 */
    @Scheduled(fixedDelayString = "${anjuhe.inactivity.scan-ms:60000}",
            initialDelayString = "${anjuhe.inactivity.initial-delay-ms:30000}")
    public void scan() {
        try {
            ZonedDateTime cnNow = ZonedDateTime.now(TimeUtil.CN);
            int hour = cnNow.getHour();
            if (hour < dayBeginHour || hour >= dayEndHour) {
                return;   // 夜间不判：睡觉本来就是长时间不动
            }
            // 当天 dayBeginHour 点（北京）换算成 UTC 墙钟 —— 库里存的是 UTC
            LocalDateTime dayBeginUtc = cnNow.toLocalDate()
                    .atTime(dayBeginHour, 0)
                    .atZone(TimeUtil.CN)
                    .withZoneSameInstant(ZoneOffset.UTC)
                    .toLocalDateTime();
            LocalDateTime nowUtc = TimeUtil.nowUtc();

            List<SensorRepo.SensorRow> rows = sensorRepo.listExtPresence();
            for (SensorRepo.SensorRow r : rows) {
                try {
                    check(r, nowUtc, dayBeginUtc);
                } catch (Exception e) {
                    // 一颗传感器出错不能拖停整轮（其余房间还要判）
                    log.warn("无活动判定失败 {} {}：{}", r.deviceId(), r.sensorKey(), e.toString());
                }
            }
        } catch (Exception e) {
            log.warn("无活动判定异常：{}", e.toString());
        }
    }

    private void check(SensorRepo.SensorRow r, LocalDateTime nowUtc, LocalDateTime dayBeginUtc) {
        if (r.lastSeenAt() == null
                || r.lastSeenAt().isBefore(nowUtc.minusSeconds(offlineTimeoutSec))) {
            return;   // 传感器不在线：不知道 ≠ 没动
        }
        if (r.lastActiveAt() == null) {
            return;   // 还没见过一次活动，没有计时起点
        }
        // 起点夹到今天白天开始：否则「昨晚 23 点最后一次活动」会在今天 07:01 立刻满 8 小时
        LocalDateTime start = r.lastActiveAt().isBefore(dayBeginUtc) ? dayBeginUtc : r.lastActiveAt();
        long idleMin = Duration.between(start, nowUtc).toMinutes();
        if (idleMin < minutes) {
            return;
        }
        if (alertRepo.countUnresolved(r.deviceId(), TYPE) > 0) {
            // 含 ACKED 一起去重：家属点了「我这就联系」但事件还没处置完，
            // 只用 countOpen（PENDING/ALERTING）会得到 0，于是每分钟再建一条 —— 刷屏
            return;
        }

        int seq = alertRepo.nextSeq(r.deviceId());
        String evidence = """
                {"rule":"NO_ACTIVITY","thresholdMin":%d,"idleMin":%d,"sensorKey":"%s",\
                "sensorName":"%s","lastActiveAt":"%s","source":"EXT_SENSOR"}"""
                .formatted(minutes, idleMin, r.sensorKey(),
                        r.displayName() == null ? "" : r.displayName(),
                        TimeUtil.toCn(r.lastActiveAt()))
                .replace("\n", "");
        long id = alertRepo.insertAlert(r.deviceId(), seq, TYPE, LEVEL, "ALERTING", SOURCE,
                evidence, nowUtc);
        deviceRepo.setHomeLevel(r.deviceId(), 2, TYPE);
        log.info("无活动告警 {} seq={}：{} 分钟没有任何活动（传感器 {}）",
                r.deviceId(), seq, idleMin, r.sensorKey());
        notify.alertCreated(r.deviceId(), TYPE, id, LEVEL);
    }
}
