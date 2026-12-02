package com.anjuhe.server.controller;

import java.time.LocalDate;
import java.util.List;

import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.AlertService;
import com.anjuhe.server.vo.Vo;

import jakarta.validation.Valid;

/** 预警列表 / 详情 / ACK / CLEAR / 安全日志 / 活动统计 */
@RestController
@RequestMapping("/api")
public class AlertController {

    private final AlertService alertService;

    public AlertController(AlertService alertService) {
        this.alertService = alertService;
    }

    /** 游标分页；type 可重复传（7 类，与 §8.13 筛选项一致） */
    @GetMapping("/devices/{deviceId}/events")
    public Vo.EventsPage events(@PathVariable String deviceId,
                                @RequestParam(required = false) List<String> type,
                                @RequestParam(required = false) Integer level,
                                @RequestParam(required = false) String state,
                                @RequestParam(required = false) String cursor,
                                @RequestParam(defaultValue = "20") int limit) {
        return alertService.page(AuthContext.userId(), deviceId, type, level, state, cursor, limit);
    }

    @GetMapping("/events/{eventId}")
    public Vo.AlertDetail detail(@PathVariable long eventId) {
        return alertService.detail(AuthContext.userId(), eventId);
    }

    /** ACK「我这就联系」：不改事件终态，与 CLEAR 物理分离（§8.4） */
    @PostMapping("/events/{eventId}/ack")
    public Vo.AckResult ack(@PathVariable long eventId, @RequestBody(required = false) Dto.AckReq req) {
        return alertService.ack(AuthContext.userId(), eventId, req == null ? null : req.note());
    }

    /** CLEAR「填写处置结果 → 提交」：result 必填 5 选 1 */
    @PostMapping("/events/{eventId}/clear")
    public Vo.ClearResult clear(@PathVariable long eventId, @Valid @RequestBody Dto.ClearReq req) {
        return alertService.clear(AuthContext.userId(), eventId, req.result(), req.remark());
    }

    @GetMapping("/devices/{deviceId}/logs")
    public Vo.LogsPage logs(@PathVariable String deviceId,
                            @RequestParam(required = false) String cursor,
                            @RequestParam(defaultValue = "20") int limit) {
        return alertService.logs(AuthContext.userId(), deviceId, cursor, limit);
    }

    @GetMapping("/devices/{deviceId}/stats/daily")
    public Vo.StatsPage stats(@PathVariable String deviceId,
                              @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate from,
                              @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate to) {
        return alertService.statsDaily(AuthContext.userId(), deviceId, from, to);
    }
}
