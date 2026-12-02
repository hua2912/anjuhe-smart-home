package com.anjuhe.server.ingress;

import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;

import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.mock.mockito.MockBean;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.service.AlertNotifyService;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * 补传（迟到）告警的推送策略。
 *
 * <p>设备断网恢复后补传的历史事件必须入库，但不能再整屏弹出来 ——
 * 否则家属会为两小时前已经结束的跌倒再被吓一次（需求文档「仅补入历史记录」）。
 */
@SpringBootTest(
        webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
        properties = {
                "huaweicloud.iotda.amqp.enabled=false"
        })
@Transactional
class LateAlertPushTest {

    private static final String DEVICE = "demo_device_01";
    private static final DateTimeFormatter EVENT_TIME =
            DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss'Z'");

    @Autowired
    private IotDaIngestService ingest;

    @Autowired
    private ObjectMapper json;

    @MockBean
    private AlertNotifyService notify;

    private ObjectNode alarm(String type, String state, int seq, String eventTime) {
        ObjectNode c = json.createObjectNode();
        c.put("alarmType", type);
        c.put("alarmState", state);
        c.put("seq", seq);
        if (eventTime != null) {
            c.put("eventTime", eventTime);
        }
        return c;
    }

    @Test
    void backfilledOldAlertIsStoredButNotPushed() {
        String twoHoursAgo = EVENT_TIME.format(LocalDateTime.now(ZoneOffset.UTC).minusHours(2));

        ingest.applyAlarm(DEVICE, alarm("sos", "ON", 1, twoHoursAgo));

        // 不推送：列表里能看到就够了
        verify(notify, never()).alertCreated(anyString(), anyString(), anyLong(), anyInt());
    }

    @Test
    void freshAlertStillPushes() {
        String justNow = EVENT_TIME.format(LocalDateTime.now(ZoneOffset.UTC));

        ingest.applyAlarm(DEVICE, alarm("sos", "ON", 2, justNow));

        verify(notify, times(1)).alertCreated(anyString(), anyString(), anyLong(), anyInt());
    }
}
