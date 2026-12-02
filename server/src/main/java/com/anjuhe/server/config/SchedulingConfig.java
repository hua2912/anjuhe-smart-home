package com.anjuhe.server.config;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.concurrent.ThreadPoolTaskScheduler;

/**
 * 定时任务开关与线程池。
 *
 * <p>为什么单独给一个池：Spring 默认调度器只有 1 个线程，
 * 「离线扫描 10 秒一次」只要有一次卡在数据库上，21:00 的简报就会被顺延 ——
 * 这类"到点必须跑"的任务不该和"高频轮询"抢同一个线程。
 *
 * <p>线程数 3 = 离线扫描 / 简报 / 清理各占一个，互不阻塞。
 * 三个任务的业务本身是幂等的，重复执行不会产生脏数据：
 * 简报靠 {@code UNIQUE(device_id, stat_date)} 覆盖，离线靠 online 标记与 open 区间判定。
 */
@Configuration
@EnableScheduling
public class SchedulingConfig {

    @Bean
    public ThreadPoolTaskScheduler taskScheduler() {
        ThreadPoolTaskScheduler scheduler = new ThreadPoolTaskScheduler();
        scheduler.setPoolSize(3);
        scheduler.setThreadNamePrefix("anjuhe-job-");
        // 关停时把正在跑的清理收尾，避免 DELETE 到一半被打断
        scheduler.setWaitForTasksToCompleteOnShutdown(true);
        scheduler.setAwaitTerminationSeconds(15);
        return scheduler;
    }
}
