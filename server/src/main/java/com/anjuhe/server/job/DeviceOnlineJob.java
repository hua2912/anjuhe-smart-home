package com.anjuhe.server.job;

import java.time.Duration;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.ConnectivityRepo;
import com.anjuhe.server.service.AlertNotifyService;

/**
 * 离线判定（唯一出口）。
 *
 * <h3>为什么必须有这个 Job</h3>
 * {@code device_shadow.online} 只是「上报时写 1 的粘性标记」：固件是长连接 MQTT，
 * 掉电/断网不会发任何「我下线了」的消息，没人会把它改回 0。实测设备断电 10 小时后
 * {@code online} 仍是 1，App 一直显示在线。所以 <b>离线这件事只能由服务端定时推断</b>，
 * 判据与 {@code DeviceRepo.onlinePredicate} 完全一致 —— 一份口径，两处共用：
 * <pre>
 *   在线 = IFNULL(online,0) = 1 AND updated_at &gt;= NOW(3) - INTERVAL {offline-timeout-sec} SECOND
 * </pre>
 *
 * <h3>它做三件事</h3>
 * <ol>
 *   <li>把「超窗未上报」的设备翻成 offline（写回 {@code device_shadow.online=0}），
 *       并闭合 {@code connectivity_event} 的 open 区间（离线时长由 SQL 的
 *       {@code TIMESTAMPDIFF} 算，避免 UTC 墙钟 +8 小时的坑）；</li>
 *   <li>派生一条 {@code DEVICE_OFFLINE} 告警，<b>只建一次</b>：同类型已有未闭环就跳过，
 *       否则每轮扫描都会再建一条（刷屏）；</li>
 *   <li>设备恢复上报时，由 {@link #onReport}（被两条上报链路调用）把告警标记为
 *       「现场已解除」—— <b>不写 CLEARED</b>，因为「重新连上了」不等于「有人处理过」，
 *       与 K3 取消 / 读数回落同一套语义（§8.5）。</li>
 * </ol>
 *
 * <h3>不做的事</h3>
 * 未绑定（{@code PENDING_REPORT}）与已移除（{@code REMOVED}）的设备不告警 ——
 * 前者可能只是扫了个码还没装，后者已经不是这户人家的设备了。
 */
@Component
public class DeviceOnlineJob {

    private static final Logger log = LoggerFactory.getLogger(DeviceOnlineJob.class);

    /** DEVICE_OFFLINE 是服务端派生的告警（设计文档 §8.13：其余三类由服务端派生） */
    private static final String TYPE = "DEVICE_OFFLINE";
    private static final int LEVEL = 2;

    private final JdbcTemplate jdbc;
    private final AlertRepo alertRepo;
    private final ConnectivityRepo connectivityRepo;
    private final AlertNotifyService notify;
    private final int offlineTimeoutSec;
    /**
     * 每台设备「我们判定出来的」在线状态，用来识别恢复的那一次翻转。
     * 不能用 {@code device_shadow.online} 判断：上报时它已经被写成 1 了，读不到翻转前的值。
     * 只在内存里存，重启后未知 —— 代价是重启后第一次恢复不推，下一轮真掉线才推，可以接受。
     */
    private final Map<String, Boolean> onlineState = new ConcurrentHashMap<>();

    public DeviceOnlineJob(JdbcTemplate jdbc, AlertRepo alertRepo, ConnectivityRepo connectivityRepo,
                           AlertNotifyService notify,
                           @Value("${anjuhe.device.offline-timeout-sec:90}") int offlineTimeoutSec) {
        this.jdbc = jdbc;
        this.alertRepo = alertRepo;
        this.connectivityRepo = connectivityRepo;
        this.notify = notify;
        this.offlineTimeoutSec = offlineTimeoutSec;
        log.info("离线判定 Job 已装配：offline-timeout-sec={}s（固件 10 秒一报，约 9 个上报周期，容忍偶发丢包）",
                offlineTimeoutSec);
    }

    /**
     * 定时扫描：找「标记为在线、但已经超时没上报」的设备。
     *
     * 实际间隔是 10 秒（`anjuhe.job.offline-scan-ms`），远短于 90 秒超时窗口，
     * 这样「超时已到」到「真正被扫到」之间最多多等 10 秒；
     * 注解里的 30000 只是配置缺失时的兜底值，不要当成实际值。
     *
     * 为什么必须轮询：**离线不是一个事件**。设备断电不会发"我下线了"，
     * 平台也不会推"某台设备 90 秒没数据"。缺失只能定时去查谁该来没来。
     */
    @Scheduled(fixedDelayString = "${anjuhe.job.offline-scan-ms:30000}",
            initialDelayString = "${anjuhe.job.offline-initial-delay-ms:15000}")
    public void scan() {
        try {
            // 这里的「now」只是算日志文案用；真正的判据在 SQL 里，用库自己的 NOW(3)
            LocalDateTime cutoff = TimeUtil.nowUtc().minusSeconds(offlineTimeoutSec);
            // ⚠️ 只选 online=1 的行：已经是 0 的设备不用每 30 秒重复闭合一次区间
            List<String> stale = jdbc.queryForList(
                    "SELECT s.device_id FROM device_shadow s "
                            + "JOIN device d ON d.device_id = s.device_id "
                            + "WHERE IFNULL(s.online,0) = 1 "
                            + "  AND s.updated_at < NOW(3) - INTERVAL ? SECOND "
                            + "  AND d.bind_state = 'BOUND'",
                    String.class, offlineTimeoutSec);
            if (stale.isEmpty()) {
                return;
            }
            log.info("离线扫描：{} 台设备超过 {} 秒没上报（{}）", stale.size(), offlineTimeoutSec, cutoff);
            for (String deviceId : stale) {
                try {
                    markOffline(deviceId);
                } catch (Exception e) {
                    // 单台失败不能让整轮扫描中断（其余设备的离线就没人管了）
                    log.warn("标记离线失败 deviceId={}：{}", deviceId, e.toString());
                }
            }
        } catch (Exception e) {
            // Job 里抛异常会让 Spring 把这一轮吞掉且不再打日志，兜住并留痕
            log.warn("离线扫描异常：{}", e.toString());
        }
    }

    /** 单台设备：翻转在线标记 → 闭合区间 → 派生告警（同类型已有未闭环就跳过） */
    @Transactional
    public void markOffline(String deviceId) {
        // 先翻转，再算别的：online=0 之后下一轮就不会重复扫到它
        //
        // ⚠️ 必须显式写 `updated_at = updated_at`：device_shadow.updated_at 是
        //    ON UPDATE CURRENT_TIMESTAMP(3)，只改 online 会把它自动刷成「现在」，
        //    于是「最后上报时间」被改成了「检测到离线的时刻」——
        //    App 上的「最后上报 10 分钟前」会突然变成「刚刚」，家属完全看不出设备其实早就断了。
        //    显式把这一列设成自身即可抑制自动更新（MySQL 语义）。
        int flipped = jdbc.update(
                "UPDATE device_shadow SET online = 0, updated_at = updated_at "
                        + "WHERE device_id = ? AND IFNULL(online,0) = 1 "
                        + "  AND updated_at < NOW(3) - INTERVAL ? SECOND",
                deviceId, offlineTimeoutSec);
        if (flipped == 0) {
            return;   // 刚刚又来了一拍上报：这一轮不算离线
        }

        LocalDateTime now = TimeUtil.nowUtc();
        connectivityRepo.closeOpen(deviceId, now);

        // 推「掉线」：lastSeenAt 给影子里的最后一次上报时刻，App 才能写「最后上报 …」
        onlineState.put(deviceId, false);
        LocalDateTime lastSeen = lastSeenAt(deviceId);
        notify.deviceOnlineChanged(deviceId, false, lastSeen != null ? lastSeen : now);

        // ⚠️ 这里不能只用 countOpen（只算 PENDING/ALERTING）：
        // 家属点了「我这就联系」之后状态变 ACKED，但设备仍然离线 ——
        // 只查未闭环会每轮再建一条，表现为「离线告警刷屏」。所以连同 ACKED 一起算。
        Integer open = jdbc.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = ? AND alert_type = ? "
                        + "AND state IN ('PENDING','ALERTING','ACKED')",
                Integer.class, deviceId, TYPE);
        if (open != null && open > 0) {
            return;   // 已经报过离线了，不重复建
        }
        int seq = alertRepo.nextSeq(deviceId);
        String evidence = "{\"rule\":\"NO_REPORT_WITHIN_" + offlineTimeoutSec + "S\",\"timeoutSec\":"
                + offlineTimeoutSec + "}";
        long id = alertRepo.insertAlert(deviceId, seq, TYPE, LEVEL, "ALERTING", "SERVER",
                evidence, now);
        log.info("设备离线告警 {} seq={}（超过 {} 秒无上报）", deviceId, seq, offlineTimeoutSec);
        notify.alertCreated(deviceId, TYPE, id, LEVEL);
        // 首页不升级：离线是「注意」级别，不能盖住跌倒 / 求助这类真实险情
        log.debug("离线不抬升 home_status，交给家属在列表里确认");
    }

    /**
     * 设备恢复上报（AMQP 属性上报 / mock 上报都会调）。
     *
     * <p>做三件事：补开一段在线区间、把离线告警标为「现场已解除」、推一条 device-cleared。
     * 全部幂等 —— 每 10 秒都会调一次，重复执行不能产生第二条 open 行。
     */
    @Transactional
    public void onReport(String deviceId) {
        try {
            connectivityRepo.open(deviceId, TimeUtil.nowUtc());
        } catch (Exception e) {
            log.warn("开在线区间失败 deviceId={}：{}", deviceId, e.toString());
        }
        // 只在「之前确实判定过离线」时推恢复 —— 否则每 10 秒一拍上报都要推一次上下线，
        // App 会疯狂刷新。启动时状态未知（map 里没有）的那一拍不推，下一轮真掉线再推。
        if (Boolean.FALSE.equals(onlineState.put(deviceId, true))) {
            notify.deviceOnlineChanged(deviceId, true, TimeUtil.nowUtc());
        }
        try {
            int marked = alertRepo.markDeviceClearedBySource(deviceId, TYPE, "SERVER");
            if (marked > 0) {
                log.info("设备恢复上报 {}，离线告警标记现场解除（仍待处置）", deviceId);
                notify.alertDeviceCleared(deviceId, TYPE);
            }
        } catch (Exception e) {
            log.warn("离线告警恢复失败 deviceId={}：{}", deviceId, e.toString());
        }
    }

    /** 最后一次上报时刻（影子里的 updated_at，UTC 墙钟） */
    private LocalDateTime lastSeenAt(String deviceId) {
        try {
            return jdbc.queryForObject("SELECT updated_at FROM device_shadow WHERE device_id = ?",
                    LocalDateTime.class, deviceId);
        } catch (Exception e) {
            return null;
        }
    }

    /** 离线时长（分钟），简报用；没有区间就是 0 */
    public long offlineMinutesSince(String deviceId, LocalDateTime from) {
        long sec = connectivityRepo.offlineSecondsSince(deviceId, from);
        return Duration.ofSeconds(sec).toMinutes();
    }
}
