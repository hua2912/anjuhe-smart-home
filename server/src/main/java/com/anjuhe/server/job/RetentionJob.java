package com.anjuhe.server.job;

import java.time.LocalDateTime;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.RetentionRepo;

/**
 * L1 数据保留期清理（FR-11.2：原始采样 30 天）。
 *
 * <h3>为什么是 03:10</h3>
 * 老人在凌晨 3 点不会有什么活动，这个点删数据最不影响使用。
 * 刻意避开 03:00 整点 —— 分区维护脚本（{@code db/partition_maintenance.sql}）
 * 默认挂在 03:00，两个任务抢同一张表会互相等锁。
 *
 * <h3>只删 L1</h3>
 * {@code sensor_sample}（原始采样）与 {@code fall_sample}（姿态采样）是「过程数据」，
 * 30 天后没有回放价值；而 {@code alert_event} / {@code safety_log} /
 * {@code activity_daily} 是 L2/L3 的**结论数据**，合规上要留更久
 * （安全日志是责任追溯凭证），一律不动。
 */
@Component
public class RetentionJob {

    private static final Logger log = LoggerFactory.getLogger(RetentionJob.class);

    /** 原始采样：主键 id + 采样时间列 */
    private static final String SENSOR_SAMPLE = "sensor_sample";
    private static final String FALL_SAMPLE = "fall_sample";

    private final RetentionRepo retentionRepo;
    private final int keepDays;
    private final int batchSize;

    private final int maxBatches;

    public RetentionJob(RetentionRepo retentionRepo,
                        @Value("${anjuhe.retention.l1-days:30}") int keepDays,
                        @Value("${anjuhe.retention.batch-size:5000}") int batchSize,
                        @Value("${anjuhe.retention.max-batches:50}") int maxBatches) {
        this.retentionRepo = retentionRepo;
        this.keepDays = keepDays;
        this.batchSize = batchSize;
        this.maxBatches = maxBatches;
        log.info("清理 Job 已装配：L1 保留 {} 天，每批 {} 行，单轮最多 {} 批", keepDays, batchSize, maxBatches);
    }

    @Scheduled(cron = "${anjuhe.job.retention-cron:0 10 3 * * *}", zone = "Asia/Shanghai")
    public void clean() {
        LocalDateTime before = TimeUtil.nowUtc().minusDays(keepDays);
        try {
            int sensor = purge(SENSOR_SAMPLE, "sampled_at", before);
            int fall = purge(FALL_SAMPLE, "sampled_at", before);
            if (sensor + fall > 0) {
                log.info("L1 清理完成：sensor_sample {} 行，fall_sample {} 行（早于 {}）", sensor, fall, before);
            } else {
                log.debug("L1 清理：没有早于 {} 的数据", before);
            }
        } catch (Exception e) {
            log.warn("L1 清理异常：{}", e.toString());
        }
    }

    /** 分批删一张表；返回总删除行数 */
    private int purge(String table, String timeColumn, LocalDateTime before) {
        int total = 0;
        for (int i = 0; i < maxBatches; i++) {
            List<Long> ids = retentionRepo.nextIds(table, timeColumn, before, batchSize);
            if (ids.isEmpty()) {
                break;
            }
            int deleted = retentionRepo.deleteByIds(table, ids);
            total += deleted;
            if (deleted < ids.size()) {
                // 有行删不掉（外键 / 锁）：不再空转，下一轮再试
                log.warn("{} 本批 {} 行只删掉 {} 行，提前结束本轮", table, ids.size(), deleted);
                break;
            }
        }
        return total;
    }
}
