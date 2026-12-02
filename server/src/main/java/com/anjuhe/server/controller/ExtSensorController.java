package com.anjuhe.server.controller;

import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.ExtSensorService;
import com.anjuhe.server.vo.Vo;

import jakarta.validation.Valid;

/**
 * 外部独立传感器（方案 4）。
 *
 * <h3>两个接口，两套身份</h3>
 * <ul>
 *   <li>{@code POST /api/devices/{id}/sensors/ext} —— <b>人</b>（家属 owner）登记一台传感器，
 *       走正常登录态；</li>
 *   <li>{@code POST /api/ext/ingest} —— <b>设备</b>上报，<b>不带登录态</b>，
 *       只认 {@code X-Sensor-Token} 头。传感器没有账号，也不该拿一个家属账号去登录。</li>
 * </ul>
 *
 * <p>⚠️ {@code /api/ext/**} 已在 {@code WebConfig} 里排除出登录拦截器 ——
 * 如果哪天有人给这段加了 {@code /api} 通配校验，这里会 401，现场表现为"传感器一直离线"。
 */
@RestController
@RequestMapping("/api")
public class ExtSensorController {

    private final ExtSensorService extSensorService;

    public ExtSensorController(ExtSensorService extSensorService) {
        this.extSensorService = extSensorService;
    }

    /** 登记一台外部传感器；返回的 token 只出现这一次 */
    @PostMapping("/devices/{deviceId}/sensors/ext")
    public Vo.ExtSensorCreated provision(@PathVariable String deviceId,
                                        @RequestBody(required = false) Dto.ExtSensorReq req) {
        return extSensorService.provision(AuthContext.userId(), deviceId, req);
    }

    /**
     * 设备上报：{@code {"presence":"ON"}}。
     *
     * <p>每次上报（含 OFF）都刷新心跳，所以传感器的在线判定是「最近 90 秒有没有报过」，
     * 与终端无关。万一设备侧 HTTP 超时重试，重复上报是幂等的（只是多写一次读数）。
     */
    @PostMapping("/ext/ingest")
    public Vo.ExtIngestResult ingest(
            @RequestHeader(name = "X-Sensor-Token", required = false) String token,
            @Valid @RequestBody Dto.ExtReportReq req) {
        return extSensorService.ingest(token, req);
    }
}
