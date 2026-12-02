package com.anjuhe.server.ingress;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.time.LocalDateTime;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.annotation.Transactional;

/**
 * 设备 seq 重启后的入库行为。
 *
 * <p>背景：固件 seq 上电从 0 开始，设备重启后从 1 重新计数；
 * 而 alert_event 的 UNIQUE(device_id, seq) 是全生命周期的。
 * 以前撞车即静默丢弃，导致重启后的设备告警全部到不了 App。
 */
@SpringBootTest(
        // WebSocket 的 ServerEndpointExporter 需要真实容器，MOCK 环境会直接报
        // "jakarta.websocket.server.ServerContainer not available"
        webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
        properties = {
                // 测试不连华为云，避免和本机运行中的服务抢队列
                "huaweicloud.iotda.amqp.enabled=false"
        })
@Transactional // 每个用例结束回滚，不污染演示数据
class DeviceAlertSeqTest {

    private static final String DEVICE = "demo_device_01";

    @Autowired
    private IotDaIngestService ingest;

    @Autowired
    private JdbcTemplate jdbc;

    @Test
    void seqCollisionInsertsWithRenumberedSeq() {
        // 该设备历史上已有 seq=1（FALL, 11-02）。设备重启后又从 1 开始，
        // 这条新事件不能被当成重复丢掉。
        LocalDateTime at = LocalDateTime.of(2026, 11, 4, 3, 50, 0);

        long id = ingest.saveDeviceAlert(DEVICE, "SOS", 3, 1, "{}", at);

        assertTrue(id > 0, "seq 撞车的新事件应重新编号入库");
        Integer seq = jdbc.queryForObject("SELECT seq FROM alert_event WHERE id = ?", Integer.class, id);
        assertNotNull(seq);
        assertNotEquals(1, seq.intValue(), "入库 seq 不能仍是撞车的 1");
    }

    @Test
    void sameEventIsNotDuplicated() {
        // 同类型 + 同一 eventTime = 设备重发，必须幂等
        LocalDateTime at = LocalDateTime.of(2026, 11, 4, 3, 55, 0);

        long first = ingest.saveDeviceAlert(DEVICE, "SOS", 3, 2, "{}", at);
        assertTrue(first > 0, "首条应入库");

        long second = ingest.saveDeviceAlert(DEVICE, "SOS", 3, 2, "{}", at);
        assertEquals(-1, second, "同类型同时刻的重发应判为重复");

        Integer n = jdbc.queryForObject(
                "SELECT COUNT(*) FROM alert_event WHERE device_id = ? AND alert_type = 'SOS' AND triggered_at = ?",
                Integer.class, DEVICE, at);
        assertEquals(1, n, "重发不应产生第二行");
    }
}
