package com.anjuhe.server.service;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.HashMap;
import java.util.Map;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.job.DeviceOnlineJob;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.ThresholdRepo;
import com.anjuhe.server.vo.Vo;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * 本地模拟上报：替代 IoTDA AMQP，让答辩现场不依赖外网。
 *
 * <p>字段与告警判定都照固件的实际行为来（《实现计划-北向.md》2.1）：
 * <ul>
 *   <li>12 个属性，其中 doorStatus 的 ON = 门<b>开</b>；</li>
 *   <li>温度是<b>双端</b>判定（高于上限或低于下限都算异常）；</li>
 *   <li>告警优先级：跌倒 / 求助 &gt; 可燃气体 &gt; 温湿度。</li>
 * </ul>
 *
 * <p>阈值从 application.yml 的 anjuhe.alert.* 读，默认值与固件演示档一致
 * （温度 &gt; 35℃ 或 &lt; 0℃、湿度 &gt; 60%、可燃气 &gt; 500 ppm）。
 * <b>改固件必须同步改这里</b>，否则会出现「设备报异常、服务端不认」。
 */
@Service
public class MockReportService {

    private static final Logger log = LoggerFactory.getLogger(MockReportService.class);

    private final DeviceRepo deviceRepo;
    private final AlertRepo alertRepo;
    /** 与真实上报共用同一条推送链路（含按角色过滤），mock 不能绕过权限 */
    private final AlertNotifyService notify;
    private final ObjectMapper json;
    /** 与真实上报共用同一套传感器档案维护逻辑，mock 不能走另一条路 */
    private final SensorService sensorService;
    /** 与真实上报共用同一套在线判定：mock 灌数据同样算「设备活着」 */
    private final DeviceOnlineJob deviceOnlineJob;
    /** 家属设定的阈值：判定优先用它，与真实上报同口径 */
    private final ThresholdRepo thresholdRepo;

    private final BigDecimal tempHigh;
    private final BigDecimal tempLow;
    private final BigDecimal humiHigh;
    private final BigDecimal gasHigh;

    public MockReportService(DeviceRepo deviceRepo, AlertRepo alertRepo,
                             AlertNotifyService notify, ObjectMapper json, SensorService sensorService,
                             DeviceOnlineJob deviceOnlineJob, ThresholdRepo thresholdRepo,
                             @Value("${anjuhe.alert.temp-alarm-c:40.0}") BigDecimal tempHigh,
                             @Value("${anjuhe.alert.temp-alarm-low-c:0.0}") BigDecimal tempLow,
                             @Value("${anjuhe.alert.humi-alarm-pct:80.0}") BigDecimal humiHigh,
                             @Value("${anjuhe.alert.gas-alarm-ppm:500.0}") BigDecimal gasHigh) {
        this.deviceRepo = deviceRepo;
        this.alertRepo = alertRepo;
        this.notify = notify;
        this.json = json;
        this.sensorService = sensorService;
        this.deviceOnlineJob = deviceOnlineJob;
        this.thresholdRepo = thresholdRepo;
        this.tempHigh = tempHigh;
        this.tempLow = tempLow;
        this.humiHigh = humiHigh;
        this.gasHigh = gasHigh;
    }

    @Transactional
    public Vo.MockResult report(Dto.MockReportReq req) {
        if (req.deviceId() == null || req.deviceId().isBlank()) {
            throw ApiException.badRequest("INVALID_PARAM", "deviceId 不能为空");
        }
        if (deviceRepo.findByDeviceId(req.deviceId()) == null) {
            throw ApiException.notFound("DEVICE_NOT_FOUND", "设备不存在：" + req.deviceId());
        }

        BigDecimal mag = magnitude(req.accelX(), req.accelY(), req.accelZ());
        deviceRepo.upsertShadow(req.deviceId(), req.temperature(), req.humidity(), req.illumination(),
                req.gas(), req.presence(), req.accelX(), req.accelY(), req.accelZ(), mag,
                req.fallStatus(), req.k3Status(), req.doorStatus(), true);

        try {
            sensorService.syncFromShadow(req.deviceId());
        } catch (Exception e) {
            log.warn("mock 后同步传感器读数失败 deviceId={}：{}", req.deviceId(), e.toString());
        }

        try {
            deviceOnlineJob.onReport(req.deviceId());
        } catch (Exception e) {
            log.warn("mock 后维护在线区间失败 deviceId={}：{}", req.deviceId(), e.toString());
        }

        // 与真实上报走同一个推送出口：演示用 mock 灌数据时，App 也能收到 shadow.updated。
        // 少了这一句，现场用 mock 演示会以为「推送坏了」。
        notify.shadowUpdated(req.deviceId());

        // 家属在 App 设的阈值优先，没设过才用 application.yml 默认值。
        // 必须与 IotDaIngestService.evaluateEnv 同口径，否则「mock 演示」和「真实上报」会给出两种结论。
        // 低温门槛不开放给家属，始终取配置值。
        ThresholdRepo.Row thr = null;
        try {
            thr = thresholdRepo.find(req.deviceId());
        } catch (Exception e) {
            log.warn("mock 读设备阈值失败，回落配置默认值：{}", e.toString());
        }
        BigDecimal eTemp = thr != null && thr.tempHigh() != null ? thr.tempHigh() : tempHigh;
        BigDecimal eHumi = thr != null && thr.humiHigh() != null ? thr.humiHigh() : humiHigh;
        BigDecimal eGas = thr != null && thr.gasHigh() != null ? thr.gasHigh() : gasHigh;

        // ---- 先算出「该报哪一类」，再决定是新建还是跳过，避免把"已存在"误报成"一切正常" ----
        String type = null;
        int level = 0;
        String evidence = null;

        if (isOn(req.fallStatus())) {
            type = "FALL";
            level = 3;
            evidence = evidence("FALL_SEQUENCE", Map.of(
                    "accelMag", mag == null ? "n/a" : mag.toPlainString(),
                    "rule", "撞击 + 之后长时间无活动"));
        } else if (isOn(req.k3Status())) {
            type = "SOS";
            level = 3;
            evidence = evidence("K3_BUTTON", Map.of("source", "板载 K3 / 语音求助"));
        } else if (over(req.gas(), eGas)) {
            type = "GAS_SMOKE";
            level = 3;
            evidence = evidence("GAS_THRESHOLD", Map.of(
                    "gas", req.gas().toPlainString(),
                    "threshold", eGas.toPlainString()));
        } else if (over(req.temperature(), eTemp) || below(req.temperature(), tempLow)
                || over(req.humidity(), eHumi)) {
            type = "ENV_ABNORMAL";
            // level 必须是 3：App 的整屏接管只认 level >= 3（见 Index.ets 的 shouldTakeover）。
            // 给 2 的话「温度超标」只会进列表，不会像跌倒那样弹窗。
            level = 3;
            Map<String, String> d = new HashMap<>();
            d.put("temperature", String.valueOf(req.temperature()));
            d.put("humidity", String.valueOf(req.humidity()));
            d.put("tempHigh", eTemp.toPlainString());
            d.put("tempLow", tempLow.toPlainString());
            d.put("humiHigh", eHumi.toPlainString());
            evidence = evidence("ENV_THRESHOLD", d);
        }

        if (type == null) {
            return new Vo.MockResult(req.deviceId(), false, null, "上报成功，各项指标正常");
        }

        // 同类型已有未闭环告警就不再新建，避免每拍刷屏；但要如实告诉调用方「是已存在」而不是「正常」
        if (alertRepo.countOpen(req.deviceId(), type) > 0) {
            return new Vo.MockResult(req.deviceId(), false, type,
                    "该类告警仍处于未处置状态，未重复创建");
        }

        int seq = alertRepo.nextSeq(req.deviceId());
        // source=SERVER：mock 是服务端灌的数据，不是真设备上报。
        // 标成 DEVICE 会导致读数恢复正常后「阈值自动闭环」关不掉它（那条只关 source=SERVER 的），
        // 演示时表现就是红灯一直亮着。
        long id = alertRepo.insertAlert(req.deviceId(), seq, type, level, "ALERTING", "SERVER",
                evidence, TimeUtil.nowUtc());
        deviceRepo.setHomeLevel(req.deviceId(), level >= 3 ? 2 : 1, type);
        log.info("mock report raised {} (id={}, seq={}) for {}", type, id, seq, req.deviceId());

        // 推给该设备的成员：按绑定关系找人，且按角色过滤类型（物业收不到跌倒）
        int sent = notify.alertCreated(req.deviceId(), type, id, level);
        return new Vo.MockResult(req.deviceId(), true, type,
                sent > 0 ? "已生成告警并推送给可见成员" : "已生成告警（当前无可见接收者，列表刷新后可见）");
    }

    private String evidence(String rule, Map<String, String> readings) {
        ObjectNode node = json.createObjectNode();
        node.put("rule", rule);
        node.set("readings", json.valueToTree(readings));
        return node.toString();
    }

    private boolean isOn(String v) {
        return "ON".equalsIgnoreCase(v);
    }

    private boolean over(BigDecimal value, BigDecimal limit) {
        return value != null && value.compareTo(limit) > 0;
    }

    private boolean below(BigDecimal value, BigDecimal limit) {
        return value != null && value.compareTo(limit) < 0;
    }

    private BigDecimal magnitude(BigDecimal x, BigDecimal y, BigDecimal z) {
        if (x == null || y == null || z == null) {
            return null;
        }
        double m = Math.sqrt(x.doubleValue() * x.doubleValue()
                + y.doubleValue() * y.doubleValue()
                + z.doubleValue() * z.doubleValue());
        return BigDecimal.valueOf(m).setScale(3, RoundingMode.HALF_UP);
    }
}
