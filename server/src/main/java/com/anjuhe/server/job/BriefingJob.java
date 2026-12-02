package com.anjuhe.server.job;

import java.time.LocalDate;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.service.AlertNotifyService;
import com.anjuhe.server.service.CareService;
import com.anjuhe.server.vo.Vo;

/**
 * 每日 21:00 自动生成简报（FR-10.1）。
 *
 * <h3>为什么放在 21:00</h3>
 * 简报是「今天过得怎么样」的总结，得等当天数据齐了再生成。
 * 21:00 老人多半已经洗漱完，子女也下班了 —— 早于这个点生成，
 * 夜间活动（22:00 之后）就统计不进去，正文会写成「今天没有什么活动」。
 *
 * <h3>三个必须注意的点</h3>
 * <ol>
 *   <li><b>时区必须是 Asia/Shanghai</b>：cron 默认走 JVM 默认区，服务器在 UTC 上就会
 *       变成 UTC 21:00（北京时间次日 5 点）生成，App 上「今日简报 21:00 生成」就成了假话。</li>
 *   <li><b>单台失败要隔离</b>：几十台设备里有一台的活动表坏了，不能让整批都生成不出来。
 *       这里逐台 try-catch，失败的只记日志，下一轮（或手动 generate 接口）会补上。</li>
 *   <li><b>重跑幂等</b>：{@code UNIQUE(device_id, stat_date)} + upsert，
 *       重启一次、或手动调一次 generate，都只是覆盖当天那一行，不会多出一份。</li>
 * </ol>
 */
@Component
public class BriefingJob {

    private static final Logger log = LoggerFactory.getLogger(BriefingJob.class);

    private final JdbcTemplate jdbc;
    private final CareService careService;
    private final AlertNotifyService notify;

    public BriefingJob(JdbcTemplate jdbc, CareService careService, AlertNotifyService notify) {
        this.jdbc = jdbc;
        this.careService = careService;
        this.notify = notify;
    }

    @Scheduled(cron = "${anjuhe.job.briefing-cron:0 0 21 * * *}", zone = "Asia/Shanghai")
    public void generateDaily() {
        LocalDate today = TimeUtil.todayCn();
        // 只给「已绑定」的设备生成：未绑定的设备还没装到老人家里，没有数据可总结
        List<String> deviceIds = jdbc.queryForList(
                "SELECT device_id FROM device WHERE bind_state = 'BOUND'", String.class);
        if (deviceIds.isEmpty()) {
            log.info("简报 Job：没有已绑定的设备，跳过");
            return;
        }

        int ok = 0;
        int failed = 0;
        for (String deviceId : deviceIds) {
            try {
                // 无鉴权版本：定时任务没有用户上下文，不走 access.requireRoles
                Vo.Briefing b = careService.generateForDevice(deviceId, today);
                ok++;
                // 推 briefing.ready：App 收到后把「今日简报 21:00 生成」换成真实内容，
                // 否则用户得手动下拉才知道简报好了
                notify.briefingReady(deviceId, today, b == null ? null : b.source());
            } catch (Exception e) {
                failed++;
                log.warn("简报生成失败 deviceId={} date={}：{}", deviceId, today, e.toString());
            }
        }
        log.info("简报 Job 完成：date={} 成功 {} 台，失败 {} 台", today, ok, failed);
    }
}
