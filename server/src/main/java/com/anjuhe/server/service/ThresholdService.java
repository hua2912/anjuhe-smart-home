package com.anjuhe.server.service;

import java.math.BigDecimal;
import java.util.Set;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.ThresholdRepo;
import com.anjuhe.server.vo.Vo;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * 温度 / 湿度 / 可燃气阈值（设备端实际判定用）。
 *
 * <h3>为什么期望值与生效值分开</h3>
 * 下发是异步的：设备可能离线、消息可能丢、刚重启会回到编译期默认值。
 * 如果只存一个值，App 会显示「已设为 40℃」而板子还在按 35℃ 报警 ——
 * 这是最伤信任的一类错。所以保存 = 期望值 + 状态，设备回报后才更新 applied_*。
 *
 * <h3>谁能改</h3>
 * 按产品决定：**所有 GUARDIAN 成员都能改**（不限 owner），每次改动写审计。
 * 网格员 / 物业不能改，也看不到 —— 阈值属于这户人家的安全参数。
 *
 * <h3>不开放低温阈值</h3>
 * 低温 0℃ 是防护底线（低体温比中暑更隐蔽），不提供修改入口。
 */
@Service
public class ThresholdService {

    private static final Logger log = LoggerFactory.getLogger(ThresholdService.class);

    /** 允许范围：太窄会误报，太宽等于关掉告警。上下限都留了工程余量 */
    private static final BigDecimal TEMP_MIN = new BigDecimal("5");
    private static final BigDecimal TEMP_MAX = new BigDecimal("60");
    private static final BigDecimal HUMI_MIN = new BigDecimal("20");
    private static final BigDecimal HUMI_MAX = new BigDecimal("95");
    private static final BigDecimal GAS_MIN = new BigDecimal("100");
    private static final BigDecimal GAS_MAX = new BigDecimal("5000");

    private final ThresholdRepo repo;
    private final IotdaMessageClient iotda;
    private final AccessService access;
    private final ObjectMapper json;
    /** 阈值属于安全参数，改动必须留痕（authz_audit），否则出事后查不到谁调的 */
    private final com.anjuhe.server.repo.UserRepo userRepo;
    private final BigDecimal defTemp;
    private final BigDecimal defHumi;
    private final BigDecimal defGas;

    public ThresholdService(ThresholdRepo repo, IotdaMessageClient iotda, AccessService access,
                            ObjectMapper json, com.anjuhe.server.repo.UserRepo userRepo,
                            @Value("${anjuhe.alert.temp-alarm-c:40.0}") BigDecimal defTemp,
                            @Value("${anjuhe.alert.humi-alarm-pct:80.0}") BigDecimal defHumi,
                            @Value("${anjuhe.alert.gas-alarm-ppm:500.0}") BigDecimal defGas) {
        this.repo = repo;
        this.iotda = iotda;
        this.access = access;
        this.json = json;
        this.userRepo = userRepo;
        this.defTemp = defTemp;
        this.defHumi = defHumi;
        this.defGas = defGas;
    }

    /** 读取：没有设置过就回编译期默认值，并标明「默认」而不是假装设过 */
    public Vo.ThresholdItem get(long userId, String deviceId) {
        requireGuardian(userId, deviceId);
        ThresholdRepo.Row row = repo.find(deviceId);
        boolean ready = iotda.available();
        if (row == null) {
            return new Vo.ThresholdItem(defTemp, defHumi, defGas, defTemp, defHumi, defGas,
                    "DEFAULT", null, null, null, ready, false);
        }
        return new Vo.ThresholdItem(row.tempHigh(), row.humiHigh(), row.gasHigh(),
                row.appliedTempHigh(), row.appliedHumiHigh(), row.appliedGasHigh(),
                row.status(), row.lastError(),
                TimeUtil.toCn(row.updatedAt()), TimeUtil.toCn(row.appliedAt()), ready,
                // 只要家属设过阈值，服务端环境告警就按这个值判（与是否下发成功无关）
                true);
    }

    /**
     * 改阈值：先落期望值（PENDING），再尝试下发，最后按结果改状态。
     *
     * <p>不把「下发成功」等同于「已生效」—— 状态只到 SENT，
     * 真正的 APPLIED 要等设备回报 threshold_report。
     */
    @Transactional
    public Vo.ThresholdItem update(long userId, String deviceId, Dto.ThresholdReq req) {
        com.anjuhe.server.repo.UserRepo.BindingRow self = requireGuardian(userId, deviceId);
        BigDecimal t = check(req.tempHigh(), TEMP_MIN, TEMP_MAX, "温度上限", "℃");
        BigDecimal h = check(req.humiHigh(), HUMI_MIN, HUMI_MAX, "湿度上限", "%RH");
        BigDecimal g = check(req.gasHigh(), GAS_MIN, GAS_MAX, "可燃气上限", "ppm");

        repo.saveDesired(deviceId, t, h, g, userId, "PENDING", null);

        ObjectNode p = json.createObjectNode();
        p.put("tempHigh", t.toPlainString());
        p.put("humiHigh", h.toPlainString());
        p.put("gasHigh", g.toPlainString());
        String err = iotda.send(deviceId, "set_threshold", p.toString());
        if (err == null) {
            repo.markStatus(deviceId, "SENT", null);
        } else if (!iotda.available()) {
            // 通道没配：期望值留着，状态说清楚，别让用户以为已经生效
            repo.markStatus(deviceId, "QUEUED", err);
        } else {
            repo.markStatus(deviceId, "FAILED", err);
        }
        log.info("阈值更新 device={} user={} t={} h={} g={} 结果={}",
                deviceId, userId, t, h, g, err == null ? "SENT" : err);
        // 留痕：阈值是安全参数，谁在什么时候改成多少必须可查（写失败不影响改阈值本身）
        try {
            userRepo.audit(userId, self.role(), "PUT", "PUT /devices/{id}/thresholds",
                    deviceId, "ALLOW", "temp=" + t + ",humi=" + h + ",gas=" + g);
        } catch (Exception ignored) {
            log.warn("阈值变更审计写入失败 device={} user={}", deviceId, userId);
        }
        return get(userId, deviceId);
    }

    /**
     * 设备回报实际生效值（由 AMQP messages/up 触发）—— **唯一**能把状态改成 APPLIED 的入口。
     *
     * 为什么要设备回报而不是下发成功就算数：IoTDA 的「消息下发」只保证送达到平台侧，
     * 设备可能没收到、收到了校验不通过、或者收到了但写完就掉电。只有它自己把
     * 当前正在用的三个值报回来，才能确认「真的按这个数在判」。
     *
     * ⚠️ 已知取舍：三个字段缺哪个就用编译期默认值补哪个。正常固件会一次报全，
     * 但如果将来只报部分字段，这里写进 applied_* 的值就有一半是"猜"的 ——
     * 真要严格，应该只更新收到的字段（COALESCE 写法），把缺失的留空。
     */
    public void applyReport(String deviceId, BigDecimal temp, BigDecimal humi, BigDecimal gas) {
        if (temp == null && humi == null && gas == null) {
            return;
        }
        BigDecimal t = temp != null ? temp : defTemp;
        BigDecimal h = humi != null ? humi : defHumi;
        BigDecimal g = gas != null ? gas : defGas;

        // 先取期望值再写：写完之后 temp_high 会被覆盖吗？不会（applyReport 只动 applied_*），
        // 但这里仍然先读，是为了在"设备回报值与期望不一致"时给出准确的两个数。
        ThresholdRepo.Row desired = repo.find(deviceId);

        repo.applyReport(deviceId, t, h, g);
        log.info("设备回报阈值 device={} t={} h={} g={}", deviceId, t, h, g);

        /*
         * ⚠️ 状态不能因为"收到了回报"就写 APPLIED。
         *
         * 设备每次 MQTT 连上都会回报一次它**当前在用的**值（固件启动时主动上报），
         * 所以这条回报可能只是"我又上电了，还在用旧值"。若直接标 APPLIED，
         * App 上就会出现「期望 40 / 实际 27 / 已确认」这种自相矛盾的界面 ——
         * 家属以为改成功了，实际设备仍按 27 判，热到 38 度也不会响。
         *
         * 只有三个值都和期望一致才是真的生效；不一致说明下发没到设备
         * （没连上、消息被拒、或设备收到但校验不通过），如实标 FAILED 并写清原因。
         */
        if (desired != null && !same(desired.tempHigh(), t, desired.humiHigh(), h, desired.gasHigh(), g)) {
            String msg = "设备回报 " + fmt(t) + "/" + fmt(h) + "/" + fmt(g)
                    + "，与期望 " + fmt(desired.tempHigh()) + "/" + fmt(desired.humiHigh())
                    + "/" + fmt(desired.gasHigh()) + " 不一致：下发未生效";
            repo.markStatus(deviceId, "FAILED", msg.length() > 180 ? msg.substring(0, 180) : msg);
            log.warn("阈值回报与期望不一致 device={} {}", deviceId, msg);
        }
    }

    /** 三组期望值是否与回报值完全一致（用 compareTo，避免 40.0 与 40.00 被判成不等） */
    private static boolean same(BigDecimal dt, BigDecimal t, BigDecimal dh, BigDecimal h,
                                BigDecimal dg, BigDecimal g) {
        return dt != null && dh != null && dg != null
                && dt.compareTo(t) == 0 && dh.compareTo(h) == 0 && dg.compareTo(g) == 0;
    }

    private static String fmt(BigDecimal v) {
        return v == null ? "-" : v.stripTrailingZeros().toPlainString();
    }

    private com.anjuhe.server.repo.UserRepo.BindingRow requireGuardian(long userId, String deviceId) {
        return access.requireRoles(userId, deviceId, Set.of(AccessService.GUARDIAN));
    }

    private BigDecimal check(BigDecimal v, BigDecimal min, BigDecimal max, String name, String unit) {
        if (v == null) {
            throw ApiException.badRequest("INVALID_PARAM", "请填写" + name);
        }
        if (v.compareTo(min) < 0 || v.compareTo(max) > 0) {
            throw ApiException.badRequest("INVALID_PARAM",
                    name + "需要在 " + min.toPlainString() + "~" + max.toPlainString() + " " + unit + " 之间");
        }
        return v.setScale(1, java.math.RoundingMode.HALF_UP);
    }
}
