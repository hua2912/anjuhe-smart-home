package com.anjuhe.server.service;

import java.math.BigDecimal;
import java.util.ArrayList;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.SensorRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;

/**
 * 一个终端（开发板）+ 多个传感器。
 *
 * <p><b>为什么传感器不是独立 device</b>：它们接在板子上、没有自己的证书/网络，
 * 平台的「一设备一 deviceId」模型套不上去；但界面和上门排查又必须知道
 * 「哪一类传感器、装在哪、最近一次读数是多少」，所以单独建 {@code device_sensor}。
 *
 * <p><b>谁写这张表</b>：只有服务端。每次属性上报后调 {@link #syncFromShadow}，
 * 用影子里最新的读数刷新对应传感器 —— 客户端不能凭空造传感器，
 * 也不能靠本地列表假装"支持多传感器"。
 *
 * <p><b>在线判定</b>：传感器自身没有心跳，跟随终端 —— 板子在线即其下传感器在线；
 * 某一项还没有读数时只显示「暂无数据」，不判离线（门磁/按钮本来就不常变）。
 */
@Service
public class SensorService {

    /** 一个传感器定义：key 对应固件属性，type 给客户端分组，defaultName 是首次建档时的默认名 */
    private record Def(String key, String type, String defaultName) {
    }

    /**
     * 传感器清单：key 与固件属性一一对应，顺序即界面顺序。
     *
     * <p>❌ 不含「跌倒」：跌倒不是一颗外接传感器，而是板载加速度计 + 算法的判定结果，
     * 它是一条**告警类型**（FALL），不是设备清单里的一项 —— 列在这里会让人以为
     * 要单独接一个跌倒传感器。
     */
    private static final List<Def> DEFS = List.of(
            new Def("temp_humi", "TEMP_HUMI", "温湿度"),
            new Def("gas", "GAS", "可燃气体"),
            new Def("lux", "LIGHT", "光照"),
            new Def("presence", "PRESENCE", "人体感应"),
            new Def("door", "DOOR", "门磁"),
            new Def("sos", "BUTTON", "求助按钮"));

    private final SensorRepo sensorRepo;
    private final DeviceRepo deviceRepo;
    private final UserRepo userRepo;
    private final AccessService access;
    /**
     * 外部传感器多久没上报算离线（秒）。
     *
     * <p>与终端的 offline-timeout-sec 共用同一个配置：外部传感器也是「心跳超窗即离线」，
     * 两套阈值分开配只会让现场排查时对不上时间。
     */
    private final int offlineTimeoutSec;

    private static final Logger log = LoggerFactory.getLogger(SensorService.class);

    /**
     * device_sensor 表是否可用。
     *
     * <p>没有跑过 {@code db/sensor_table.sql} 时这里会一直是 false：
     * 传感器列表返回空、上报同步直接跳过，都只提示一次 ——
     * 不能让"一张还没建的表"把控制台刷满 SQL 异常。
     */
    private volatile boolean tableAvailable = true;

    private void markTableMissing(DataAccessException e) {
        if (tableAvailable) {
            tableAvailable = false;
            log.warn("device_sensor 表不可用（{}）。请用 root 执行 db/sensor_table.sql；"
                    + "在此之前设备页的传感器会显示为空。", e.getMostSpecificCause().getMessage());
        }
    }

    public SensorService(SensorRepo sensorRepo, DeviceRepo deviceRepo, UserRepo userRepo,
                         AccessService access,
                         @Value("${anjuhe.device.offline-timeout-sec:90}") int offlineTimeoutSec) {
        this.sensorRepo = sensorRepo;
        this.deviceRepo = deviceRepo;
        this.userRepo = userRepo;
        this.access = access;
        this.offlineTimeoutSec = offlineTimeoutSec;
    }

    /**
     * 用最新影子刷新传感器读数（属性上报 / mock 上报后都调用）。
     *
     * <p>只写「这一拍确实有值」的项：固件属性是可变集合（加速度整组可能不报），
     * 拿到 null 就跳过，不能把上一拍的好读数清成「暂无数据」。
     *
     * <p>表还没建时（没跑 db/sensor_table.sql）只提示一次，然后**静默跳过** ——
     * 固件 10 秒一报，不这样的话控制台每 10 秒刷一次 SQL 异常，
     * 真正的告警问题就被淹没了。
     */
    @Transactional
    public void syncFromShadow(String deviceId) {
        if (!tableAvailable) {
            return;
        }
        DeviceRepo.ShadowRow s = deviceRepo.shadowOf(deviceId);
        if (s == null) {
            return;
        }
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        String loc = d == null || d.installLocation() == null ? "" : d.installLocation();
        try {
            for (Def def : DEFS) {
                String reading = readingOf(def.key(), s);
                if (reading == null) {
                    continue;
                }
                sensorRepo.upsertReading(deviceId, def.key(), def.type(), def.defaultName(), loc, reading);
            }
        } catch (DataAccessException e) {
            markTableMissing(e);
        }
    }

    /** 某台终端的传感器清单（成员都能看；手机号等敏感字段不在这张表里） */
    public Vo.SensorList list(long userId, String deviceId) {
        access.requireMember(userId, deviceId);
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        // 板载传感器的在线跟随终端：板子断了，挂在它下面的传感器一个都收不到数据
        boolean deviceOnline = d != null && d.online();
        List<Vo.SensorItem> items = new ArrayList<>();
        if (!tableAvailable) {
            return new Vo.SensorList(d == null ? "" : d.deviceId(), deviceOnline, items);
        }
        try {
            for (SensorRepo.SensorRow r : sensorRepo.listOf(deviceId)) {
                items.add(itemOf(r, deviceOnline));
            }
        } catch (DataAccessException e) {
            markTableMissing(e);
            return new Vo.SensorList(d == null ? "" : d.deviceId(), deviceOnline, new ArrayList<>());
        }
        return new Vo.SensorList(d == null ? "" : d.deviceId(), deviceOnline, items);
    }

    /**
     * 一行传感器 → 对外的 VO，**在线状态逐条算**。
     *
     * <p>板载的跟终端；外部独立传感器有自己的心跳（{@code last_seen_at}），
     * 板子断了它照样能报，反过来也一样 —— 所以两者不能共用一个 online，
     * 否则会出现「外部传感器明明在上报，界面却跟着板子显示离线」。
     */
    private Vo.SensorItem itemOf(SensorRepo.SensorRow r, boolean deviceOnline) {
        boolean online;
        if (r.external()) {
            online = r.lastSeenAt() != null
                    && r.lastSeenAt().isAfter(TimeUtil.nowUtc().minusSeconds(offlineTimeoutSec));
        } else {
            online = deviceOnline;
        }
        String name = r.displayName() == null || r.displayName().isEmpty()
                ? fallbackName(r.sensorKey()) : r.displayName();
        return new Vo.SensorItem(r.sensorKey(), r.sensorType(), name, r.installLocation(),
                online, r.lastReading(), TimeUtil.toCn(r.lastSeenAt()), r.external());
    }

    /** 改名字 / 安装位置（仅 owner；传感器档案是设备事实，不能由客户端新增） */
    @Transactional
    public Vo.SensorItem rename(long userId, String deviceId, String sensorKey, Dto.UpdateSensorReq req) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        if (!tableAvailable) {
            throw ApiException.conflict("SENSOR_TABLE_MISSING", "传感器表还没建立，请先在数据库执行 db/sensor_table.sql");
        }
        if (sensorRepo.find(deviceId, sensorKey) == null) {
            throw ApiException.notFound("SENSOR_NOT_FOUND", "这台终端下没有该传感器：" + sensorKey);
        }
        sensorRepo.rename(deviceId, sensorKey, blankToNull(req.displayName()), blankToNull(req.installLocation()));
        SensorRepo.SensorRow r = sensorRepo.find(deviceId, sensorKey);
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        return itemOf(r, d != null && d.online());
    }

    // ---------------- 内部 ----------------

    /** 把影子里的原始值翻成给人看的读数；没有数据返回 null（表示"这一拍不用更新"） */
    private String readingOf(String key, DeviceRepo.ShadowRow s) {
        switch (key) {
            case "temp_humi": {
                String t = s.temperature() == null ? null : trim(s.temperature()) + "℃";
                String h = s.humidity() == null ? null : trim(s.humidity()) + "%RH";
                if (t == null && h == null) {
                    return null;
                }
                return t == null ? h : (h == null ? t : t + " / " + h);
            }
            case "gas":
                return s.gas() == null ? null : trim(s.gas()) + " ppm";
            case "lux":
                return s.illumination() == null ? null : trim(s.illumination()) + " lx";
            case "presence":
                return onOff(s.presence()) == null ? null : (onOff(s.presence()) ? "有人" : "无人");
            case "door":
                // 固件 doorStatus=ON 表示门是<b>开</b>的
                return onOff(s.doorStatus()) == null ? null : (onOff(s.doorStatus()) ? "开" : "关");
            case "sos":
                return onOff(s.k3Status()) == null ? null : (onOff(s.k3Status()) ? "已按下" : "未按下");
            default:
                return null;
        }
    }

    private static Boolean onOff(String v) {
        if (v == null || v.isBlank()) {
            return null;
        }
        return "ON".equalsIgnoreCase(v) || "TRUE".equalsIgnoreCase(v) || "1".equals(v);
    }

    /** 27.50 → 27.5；避免把 27.500000 这种尾零打到界面上 */
    private static String trim(BigDecimal v) {
        return v.stripTrailingZeros().toPlainString();
    }

    private static String fallbackName(String key) {
        for (Def d : DEFS) {
            if (d.key().equals(key)) {
                return d.defaultName();
            }
        }
        // 外部传感器：key 是 presence_ext / presence_ext2 这种派生名，
        // 不在 DEFS 里也要给人看得懂的名字（第一次上报前 App 就可能已经拉到这一行）
        if (key != null && key.startsWith("presence")) {
            return "人体感应";
        }
        return key;
    }

    private static String blankToNull(String s) {
        if (s == null) {
            return null;
        }
        String t = s.trim();
        return t.isEmpty() ? null : t;
    }
}
