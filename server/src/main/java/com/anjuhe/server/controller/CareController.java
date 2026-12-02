package com.anjuhe.server.controller;

import java.time.LocalDate;

import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.CareService;
import com.anjuhe.server.vo.Vo;

import jakarta.validation.Valid;

/** AI 简报（FR-10）/ 基线只读（FR-6）/ 知情同意（FR-11.5） */
@RestController
@RequestMapping("/api")
public class CareController {

    private final CareService careService;

    public CareController(CareService careService) {
        this.careService = careService;
    }

    @GetMapping("/devices/{deviceId}/briefing")
    public Vo.Briefing briefing(@PathVariable String deviceId,
                                @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate date) {
        return careService.briefing(AuthContext.userId(), deviceId, date);
    }

    /**
     * 最近 N 天的简报（新的在前），默认 30 条。
     * App 的「历史简报」用它，不再按天循环打 3 次单日接口。
     */
    @GetMapping("/devices/{deviceId}/briefings")
    public Vo.BriefingPage briefings(@PathVariable String deviceId,
                                     @RequestParam(defaultValue = "30") int limit) {
        return careService.listBriefings(AuthContext.userId(), deviceId, limit);
    }

    /** 手动触发，答辩现场演示用；同一台设备 1 次/分钟（§6.2），超限 429 RATE_LIMITED */
    @PostMapping("/devices/{deviceId}/briefing/generate")
    public Vo.Briefing generate(@PathVariable String deviceId,
                                @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate date) {
        return careService.generate(AuthContext.userId(), deviceId, date);
    }

    /** 只读：不存在任何切换 / 重置 / 暂停接口（§8.8） */
    @GetMapping("/devices/{deviceId}/baseline")
    public Vo.Baseline baseline(@PathVariable String deviceId) {
        return careService.baseline(AuthContext.userId(), deviceId);
    }

    @GetMapping("/consent/{deviceId}")
    public Vo.ConsentPage consents(@PathVariable String deviceId) {
        return careService.consents(AuthContext.userId(), deviceId);
    }

    /** 访问记录（隐私页）：谁在什么时候看过这户人家的数据 */
    @GetMapping("/devices/{deviceId}/access-logs")
    public Vo.AccessLogPage accessLogs(@PathVariable String deviceId) {
        return careService.accessLogs(AuthContext.userId(), deviceId);
    }

    @PostMapping("/consent/{deviceId}")
    public ResponseEntity<Void> submitConsent(@PathVariable String deviceId,
                                             @Valid @RequestBody Dto.ConsentReq req) {
        careService.submitConsent(AuthContext.userId(), deviceId, req);
        return ResponseEntity.status(201).build();
    }
}
