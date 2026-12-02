package com.anjuhe.server.controller;

import java.time.LocalDate;

import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.service.ReportService;
import com.anjuhe.server.vo.Vo;

/** 周报 / 月报（§5.2）。只有照护角色可看，网格员与物业 403。 */
@RestController
@RequestMapping("/api")
public class ReportController {

    private final ReportService reportService;

    public ReportController(ReportService reportService) {
        this.reportService = reportService;
    }

    /** 最近 7 天；date 传了就以那天为结束日（方便看历史某周） */
    @GetMapping("/devices/{deviceId}/reports/weekly")
    public Vo.PeriodReport weekly(@PathVariable String deviceId,
                                 @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate date) {
        return reportService.weekly(AuthContext.userId(), deviceId, date);
    }

    /** 最近 30 天 */
    @GetMapping("/devices/{deviceId}/reports/monthly")
    public Vo.PeriodReport monthly(@PathVariable String deviceId,
                                   @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate date) {
        return reportService.monthly(AuthContext.userId(), deviceId, date);
    }
}
