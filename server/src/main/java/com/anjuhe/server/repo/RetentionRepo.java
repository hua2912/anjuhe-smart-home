package com.anjuhe.server.repo;

import java.time.LocalDateTime;
import java.util.List;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

/**
 * L1 原始数据的保留期清理。
 *
 * <p>为什么<b>分批删</b>而不是一条 {@code DELETE ... WHERE sampled_at < ?}：
 * 演示机上 30 天的采样是几十万行，一条大 DELETE 会开一个长事务，
 * 锁住整张表 —— 期间设备上报写不进来（影子虽然不在这张表，但同一连接池会被占满），
 * 表现就是「App 读数卡住不动」。按主键范围每批 5000 行，单批毫秒级，
 * 中间失败也只丢这一批，下一轮继续。
 *
 * <p>{@code sensor_sample} 是分区表，理论上整分区 DROP 更快（见
 * {@code db/partition_maintenance.sql}）；但分区维护依赖 MySQL event_scheduler，
 * 演示环境不一定开着，这里保留按行删除作为兜底 —— 两者都跑也不会出错。
 */
@Repository
public class RetentionRepo {

    private final JdbcTemplate jdbc;

    public RetentionRepo(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    /** 取一批待删主键（按主键升序，保证每批不重复扫） */
    public List<Long> nextIds(String table, String timeColumn, LocalDateTime before, int batch) {
        return jdbc.queryForList(
                "SELECT id FROM " + table + " WHERE " + timeColumn + " < ? ORDER BY id LIMIT ?",
                Long.class, before, batch);
    }

    /** 删一批；返回实际删除行数 */
    public int deleteByIds(String table, List<Long> ids) {
        if (ids.isEmpty()) {
            return 0;
        }
        StringBuilder in = new StringBuilder();
        for (int i = 0; i < ids.size(); i++) {
            in.append(i == 0 ? "" : ",").append(ids.get(i));
        }
        // 表名与列名都是本类里写死的常量，不来自用户输入；id 是上面查出来的 BIGINT
        return jdbc.update("DELETE FROM " + table + " WHERE id IN (" + in + ")");
    }

    /** 超期行数（日志与自检用） */
    public long countExpired(String table, String timeColumn, LocalDateTime before) {
        Long n = jdbc.queryForObject(
                "SELECT COUNT(*) FROM " + table + " WHERE " + timeColumn + " < ?",
                Long.class, before);
        return n == null ? 0L : n;
    }
}
