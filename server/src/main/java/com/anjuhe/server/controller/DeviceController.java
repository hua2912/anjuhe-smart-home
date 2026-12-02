package com.anjuhe.server.controller;

import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PatchMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.DeviceService;
import com.anjuhe.server.service.SensorService;
import com.anjuhe.server.service.ThresholdService;
import com.anjuhe.server.vo.Vo;

import jakarta.validation.Valid;

/** 设备列表 / 添加 / 移除 / 实时状态（§8.12） */
@RestController
@RequestMapping("/api")
public class DeviceController {

    private final DeviceService deviceService;
    private final SensorService sensorService;
    private final ThresholdService thresholdService;

    public DeviceController(DeviceService deviceService, SensorService sensorService,
                            ThresholdService thresholdService) {
        this.deviceService = deviceService;
        this.sensorService = sensorService;
        this.thresholdService = thresholdService;
    }

    @GetMapping("/devices")
    public Vo.DeviceList list() {
        return deviceService.list(AuthContext.userId());
    }

    @PostMapping("/devices")
    public ResponseEntity<Vo.DeviceItem> add(@Valid @RequestBody Dto.AddDeviceReq req) {
        Vo.DeviceItem item = deviceService.add(AuthContext.userId(), req);
        return ResponseEntity.status(201).body(item);
    }

    /** 给已添加的设备改名 / 改安装位置（仅 owner） */
    @PatchMapping("/devices/{deviceId}")
    public Vo.DeviceItem updateDevice(@PathVariable String deviceId,
                                      @Valid @RequestBody Dto.UpdateDeviceReq req) {
        return deviceService.updateDevice(AuthContext.userId(), deviceId, req);
    }

    /** 逻辑删：device.bind_state='REMOVED'，历史记录全部保留 */
    @DeleteMapping("/devices/{deviceId}")
    public ResponseEntity<Void> remove(@PathVariable String deviceId) {
        deviceService.remove(AuthContext.userId(), deviceId);
        return ResponseEntity.noContent().build();
    }

    /**
     * 更新老人称呼 / 住址 / 联系电话（仅 owner）。
     *
     * <p>住址按「小区 · 楼栋门牌」存 —— 只写「2 单元 501」的话，上门的人进不了小区。
     */
    @PatchMapping("/devices/{deviceId}/elder")
    public Vo.DeviceItem updateElder(@PathVariable String deviceId,
                                     @Valid @RequestBody Dto.UpdateElderReq req) {
        return deviceService.updateElder(AuthContext.userId(), deviceId, req);
    }

    // ---------------- 多人连接同一块板：邀请 / 成员 / 待接受 ----------------

    /** 邀请他人连接本机；生成 PENDING_ACCEPT，等对方接受（§2.4） */
    @PostMapping("/devices/{deviceId}/bindings")
    public ResponseEntity<Vo.BindingResult> invite(@PathVariable String deviceId,
                                                  @Valid @RequestBody Dto.InviteReq req) {
        return ResponseEntity.status(201).body(deviceService.invite(AuthContext.userId(), deviceId, req));
    }

    /** 设备成员（仅 owner） */
    @GetMapping("/devices/{deviceId}/bindings")
    public Vo.BindingList members(@PathVariable String deviceId) {
        return deviceService.members(AuthContext.userId(), deviceId);
    }

    /** 移除成员 / 撤销邀请；不删历史（§2.5） */
    @DeleteMapping("/devices/{deviceId}/bindings/{bindingId}")
    public ResponseEntity<Void> unbindMember(@PathVariable String deviceId, @PathVariable long bindingId) {
        deviceService.unbindMember(AuthContext.userId(), deviceId, bindingId);
        return ResponseEntity.noContent().build();
    }

    /** 我收到的待接受邀请 —— 不需要已是成员，否则永远看不到邀请 */
    @GetMapping("/users/me/invitations")
    public Vo.InvitationList invitations() {
        return deviceService.invitations(AuthContext.userId());
    }

    @PostMapping("/users/me/invitations/{bindingId}/accept")
    public Vo.BindingResult acceptInvitation(@PathVariable long bindingId) {
        return deviceService.acceptInvitation(AuthContext.userId(), bindingId);
    }

    @DeleteMapping("/users/me/invitations/{bindingId}")
    public ResponseEntity<Void> declineInvitation(@PathVariable long bindingId) {
        deviceService.declineInvitation(AuthContext.userId(), bindingId);
        return ResponseEntity.noContent().build();
    }

    // ---------------- 终端下的传感器 ----------------

    /** 这台开发板下挂了哪些传感器、各自最近读数（成员可见） */
    @GetMapping("/devices/{deviceId}/sensors")
    public Vo.SensorList sensors(@PathVariable String deviceId) {
        return sensorService.list(AuthContext.userId(), deviceId);
    }

    /** 改传感器名字 / 位置（仅 owner） */
    @PatchMapping("/devices/{deviceId}/sensors/{sensorKey}")
    public Vo.SensorItem renameSensor(@PathVariable String deviceId, @PathVariable String sensorKey,
                                      @Valid @RequestBody Dto.UpdateSensorReq req) {
        return sensorService.rename(AuthContext.userId(), deviceId, sensorKey, req);
    }

    /** 读取温度 / 湿度 / 可燃气阈值（期望值 + 设备生效值） */
    @GetMapping("/devices/{deviceId}/thresholds")
    public Vo.ThresholdItem thresholds(@PathVariable String deviceId) {
        return thresholdService.get(AuthContext.userId(), deviceId);
    }

    /**
     * 设置阈值：所有家属（GUARDIAN）可改，改动写审计并异步下发到板子。
     *
     * <p>返回里 {@code status} 只到 SENT；真正生效要等设备回报 threshold_report，
     * 届时 {@code applied*} 才会变。
     */
    @PutMapping("/devices/{deviceId}/thresholds")
    public Vo.ThresholdItem updateThresholds(@PathVariable String deviceId,
                                             @RequestBody Dto.ThresholdReq req) {
        return thresholdService.update(AuthContext.userId(), deviceId, req);
    }

    /**
     * 下行命令占位（§9.1）：**固定 501 COMMAND_NOT_SUPPORTED**。
     *
     * <p>不写成 404：404 会被理解成"接口不存在 / 路径写错"，
     * 501 才是"接口在、能力没有"。请求体结构预留给二期（{@code {cmd, params}}）。
     */
    @PostMapping("/devices/{deviceId}/commands")
    public ResponseEntity<Void> command(@PathVariable String deviceId,
                                        @RequestBody(required = false) Object body) {
        deviceService.command(AuthContext.userId(), deviceId, body);
        return ResponseEntity.status(501).build();   // 正常不会到这里：service 直接抛 501
    }

    /** 实时状态；GRID / PROPERTY 拿不到 sensors 字段（服务端裁剪） */
    @GetMapping("/devices/{deviceId}/shadow")
    public Vo.Shadow shadow(@PathVariable String deviceId) {
        return deviceService.shadow(AuthContext.userId(), deviceId);
    }
}
