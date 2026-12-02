package com.anjuhe.server.service;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Locale;
import java.util.UUID;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.SensorRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;

/**
 * 外部独立传感器（方案 4）：不接开发板、自己联网上报的人体传感器。
 *
 * <h3>为什么不接板子</h3>
 * 板载 PIR 只有一个点位，卧室/卫生间覆盖不到；而 RK2206 的排针有限，
 * 每加一路就要改固件重烧。外部传感器自己带 WiFi/Zigbee，只要能把
 * 「有人 / 无人」推到服务端就够了。
 *
 * <h3>它和板载传感器的三个差别</h3>
 * <ol>
 *   <li><b>身份</b>：每条有自己的 {@code ingest_token}，设备端只带 token 上报，
 *       不需要账号密码 —— 一个传感器没有账号体系里的位置；</li>
 *   <li><b>在线</b>：看自己的 {@code last_seen_at}，板子离线不影响它；</li>
 *   <li><b>告警</b>：能参与 {@code NO_ACTIVITY}（长时间无活动），
 *       而板载 PIR 只做「门开昏迷」的现场判定。判定本身在
 *       {@link com.anjuhe.server.job.InactivityJob} 里，这里只负责写数据。</li>
 * </ol>
 *
 * <h3>安全边界</h3>
 * <ul>
 *   <li>token 32 位十六进制随机串，落在 {@code device_sensor.ingest_token}（唯一索引）；</li>
 *   <li>上报只接受 {@code presence} 一个字段：外部设备若能写温度/可燃气，
 *       就能伪造环境告警把真实险情淹掉；</li>
 *   <li>token 泄露只影响这一颗传感器的读数，动不了别的设备。</li>
 * </ul>
 */
@Service
public class ExtSensorService {

    private static final Logger log = LoggerFactory.getLogger(ExtSensorService.class);

    /** 外部传感器的固定 key 前缀；同名已存在就往后编号（ext2/ext3…），不能顶掉人家已有的 */
    private static final String KEY_PREFIX = "presence_ext";
    private static final String SENSOR_TYPE = "PRESENCE";
    /** 无活动告警类型（与 §8.13 的 7 类枚举一致，不是新造的类型） */
    private static final String NO_ACTIVITY = "NO_ACTIVITY";

    private final SensorRepo sensorRepo;
    private final AlertRepo alertRepo;
    private final DeviceRepo deviceRepo;
    private final UserRepo userRepo;
    private final AccessService access;
    private final AlertNotifyService notify;

    public ExtSensorService(SensorRepo sensorRepo, AlertRepo alertRepo, DeviceRepo deviceRepo,
                            UserRepo userRepo, AccessService access, AlertNotifyService notify) {
        this.sensorRepo = sensorRepo;
        this.alertRepo = alertRepo;
        this.deviceRepo = deviceRepo;
        this.userRepo = userRepo;
        this.access = access;
        this.notify = notify;
    }

    /**
     * 登记一台外部传感器（仅家属 owner）。
     *
     * <p>token 只在这次响应里返回一次：库里存的是同一个串，但接口不会再吐出来 ——
     * 想看就得重新登记一台，或由运维直接查库。这样"手机截个图就到处传"的风险小一点。
     */
    @Transactional
    public Vo.ExtSensorCreated provision(long userId, String deviceId, Dto.ExtSensorReq req) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        if (d == null) {
            throw ApiException.notFound("DEVICE_NOT_FOUND", "设备不存在");
        }

        String key = nextKey(deviceId);
        String token = newToken();
        String name = blankToNull(req == null ? null : req.displayName());
        String loc = blankToNull(req == null ? null : req.installLocation());
        if (name == null) {
            name = "人体感应";
        }
        if (loc == null) {
            // 不继承终端位置：外部传感器本来就是为了"装在板子覆盖不到的房间"，
            // 继承成客厅反而会让人以为它也在客厅。
            loc = "";
        }
        try {
            sensorRepo.insertExt(deviceId, key, SENSOR_TYPE, name, loc, token);
        } catch (DuplicateKeyException e) {
            // nextKey 已经避开重名，走到这里基本是并发登记：换一个再试一次
            key = key + "_" + System.currentTimeMillis() % 1000;
            sensorRepo.insertExt(deviceId, key, SENSOR_TYPE, name, loc, token);
        }
        log.info("登记外部传感器 {} key={} token={}...…", deviceId, key, token.substring(0, 6));
        return new Vo.ExtSensorCreated(deviceId, key, name, token, "/api/ext/ingest");
    }

    /**
     * 设备端上报一次（免登录，靠 header 里的 token 认身份）。
     *
     * <p>收到 {@code ON} 时除了刷新读数，还要把该设备上未闭环的 {@code NO_ACTIVITY}
     * 标成「现场解除」—— 人动了就说明之前那次无活动结束了。注意是
     * <b>现场解除而不是已处置</b>：家属可能压根没看到那条告警，处置记录必须由人写（§8.5）。
     */
    @Transactional
    public Vo.ExtIngestResult ingest(String token, Dto.ExtReportReq req) {
        String t = token == null ? "" : token.trim();
        if (t.isEmpty()) {
            throw ApiException.unauthorized("MISSING_SENSOR_TOKEN", "缺少传感器令牌");
        }
        SensorRepo.SensorRow row = sensorRepo.findByToken(t);
        if (row == null || !row.external()) {
            // 不区分「没有这个 token」和「token 用来报的不是外部传感器」—— 都是无效凭证
            throw ApiException.unauthorized("UNKNOWN_SENSOR_TOKEN", "令牌无效");
        }
        boolean active = parseOn(req.presence());
        String reading = active ? "有人" : "无人";

        int updated = sensorRepo.markExt(row.deviceId(), row.sensorKey(), reading, active);
        if (updated == 0) {
            // 档案在查询与更新之间被删了（App 里移除设备会级联删传感器）
            throw ApiException.notFound("SENSOR_NOT_FOUND", "传感器档案已不存在");
        }
        notify.sensorUpdated(row.deviceId(), row.sensorKey());

        if (active) {
            clearInactivity(row.deviceId());
        }
        LocalDateTime now = TimeUtil.nowUtc();
        LocalDateTime lastActive = active ? now : row.lastActiveAt();
        return new Vo.ExtIngestResult(row.deviceId(), row.sensorKey(), reading,
                TimeUtil.toCn(now), TimeUtil.toCn(lastActive));
    }

    /** 人动了 → 之前那条无活动告警标记现场解除（仍待处置）；没有就不做事 */
    private void clearInactivity(String deviceId) {
        try {
            int marked = alertRepo.markDeviceClearedBySource(deviceId, NO_ACTIVITY, "SERVER");
            if (marked == 0) {
                return;
            }
            log.info("外部传感器报「有人」 {}，无活动告警标记现场解除（仍待处置）", deviceId);
            notify.alertDeviceCleared(deviceId, NO_ACTIVITY);
            if (alertRepo.countOpenAny(deviceId) > 0) {
                deviceRepo.setHomeLevel(deviceId, 1, "AWAITING_REVIEW");
            } else {
                deviceRepo.setHomeLevel(deviceId, 0, "ALL_CLEAR");
            }
        } catch (Exception e) {
            // 告警侧失败不能影响读数落库：设备端只看 HTTP 200，否则会不停重试
            log.warn("解除无活动告警失败 deviceId={}：{}", deviceId, e.toString());
        }
    }

    private static boolean parseOn(String v) {
        String s = v == null ? "" : v.trim().toUpperCase(Locale.ROOT);
        return switch (s) {
            case "ON", "1", "TRUE", "HIGH", "有人" -> true;
            case "OFF", "0", "FALSE", "LOW", "无人" -> false;
            default -> throw ApiException.badRequest("BAD_PRESENCE",
                    "presence 只接受 ON / OFF，收到：" + v);
        };
    }

    /** presence_ext → presence_ext2 → presence_ext3 …（sensor_key 只有 16 字符，够用到 ext9999） */
    private String nextKey(String deviceId) {
        List<SensorRepo.SensorRow> rows = sensorRepo.listOf(deviceId);
        String key = KEY_PREFIX;
        int n = 1;
        while (hasKey(rows, key)) {
            n++;
            key = KEY_PREFIX + n;
        }
        return key;
    }

    private static boolean hasKey(List<SensorRepo.SensorRow> rows, String key) {
        for (SensorRepo.SensorRow r : rows) {
            if (key.equals(r.sensorKey())) {
                return true;
            }
        }
        return false;
    }

    private static String newToken() {
        return UUID.randomUUID().toString().replace("-", "");
    }

    private static String blankToNull(String s) {
        if (s == null) {
            return null;
        }
        String t = s.trim();
        return t.isEmpty() ? null : t;
    }
}
