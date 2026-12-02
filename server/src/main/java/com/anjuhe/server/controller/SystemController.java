package com.anjuhe.server.controller;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.job.BriefingJob;
import com.anjuhe.server.job.DeviceOnlineJob;
import com.anjuhe.server.job.RetentionJob;
import com.anjuhe.server.service.MockReportService;
import com.anjuhe.server.vo.Vo;

/** 健康检查与本地模拟上报（替代 IoTDA AMQP，答辩不依赖外网） */
@RestController
@RequestMapping("/api")
public class SystemController {

    private final JdbcTemplate jdbc;
    private final MockReportService mockReportService;
    /** 演示用：手动触发定时任务，避免为了验证等到 21:00 */
    private final DeviceOnlineJob deviceOnlineJob;
    private final BriefingJob briefingJob;
    private final RetentionJob retentionJob;

    public SystemController(JdbcTemplate jdbc, MockReportService mockReportService,
                            DeviceOnlineJob deviceOnlineJob, BriefingJob briefingJob,
                            RetentionJob retentionJob) {
        this.jdbc = jdbc;
        this.mockReportService = mockReportService;
        this.deviceOnlineJob = deviceOnlineJob;
        this.briefingJob = briefingJob;
        this.retentionJob = retentionJob;
    }

    @GetMapping("/health")
    public Vo.Health health() {
        boolean dbOk;
        try {
            jdbc.queryForObject("SELECT 1", Integer.class);
            dbOk = true;
        } catch (Exception e) {
            dbOk = false;
        }
        // 注意用 nowCn()：toCn() 是「UTC 墙钟 -> +08:00」，套在 LocalDateTime.now() 上会多转 8 小时
        return new Vo.Health(dbOk ? "UP" : "DEGRADED", dbOk, TimeUtil.nowCn());
    }

    /**
     * 模拟设备上报。真实链路（P2）是 IoTDA → AMQP → IotDaAmqpListener → 同一个 report 逻辑。
     * 注意：这个接口需要登录后的 token，生产环境必须删掉。
     */
    @PostMapping("/mock/report")
    public Vo.MockResult report(@RequestBody Dto.MockReportReq req) {
        return mockReportService.report(req);
    }

    // ---------------- 定时任务手动触发（演示用） ----------------
    //
    // 为什么要有这三个：离线要等 90 秒、简报要等 21:00、清理要等凌晨 3 点，
    // 答辩现场不可能等。它们调用的是与定时触发**完全相同**的方法，
    // 不存在"手动走一条路、定时走另一条路"的割裂。
    // ⚠️ 生产环境请删掉：任何登录用户都能手动跑一轮清理。

    /** 立刻扫一轮离线（正常每 30 秒一次） */
    @PostMapping("/system/jobs/offline/scan")
    public Vo.JobResult scanOffline() {
        deviceOnlineJob.scan();
        return new Vo.JobResult("DEVICE_ONLINE_SCAN", true, "已扫描一轮，见服务端日志");
    }

    /** 立刻生成当天简报（正常每天 21:00） */
    @PostMapping("/system/jobs/briefing/generate")
    public Vo.JobResult generateBriefing() {
        briefingJob.generateDaily();
        return new Vo.JobResult("BRIEFING", true, "已为所有已绑定设备生成 " + TimeUtil.todayCn() + " 的简报");
    }

    /** 立刻清一轮 L1 过期数据（正常每天 03:10） */
    @PostMapping("/system/jobs/retention/clean")
    public Vo.JobResult cleanRetention() {
        retentionJob.clean();
        return new Vo.JobResult("RETENTION", true, "已清理超过保留期的 sensor_sample / fall_sample");
    }
}
