package com.anjuhe.server.controller;

import java.nio.file.Path;

import org.springframework.core.io.FileSystemResource;
import org.springframework.core.io.Resource;
import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.DataRequestService;
import com.anjuhe.server.vo.Vo;

/**
 * 数据导出 / 删除 / 工单查询（§8.2 ~ §8.4）。
 *
 * <p>受理一律 202：真正的导出在后台跑，App 用 WS 的 {@code data_request.ready}
 * 或轮询 {@code GET /data-requests/:id} 看结果。
 */
@RestController
@RequestMapping("/api")
public class DataRequestController {

    private final DataRequestService service;

    public DataRequestController(DataRequestService service) {
        this.service = service;
    }

    /** 异步导出（json）；只给 GUARDIAN owner */
    @PostMapping("/devices/{deviceId}/exports")
    public ResponseEntity<Vo.DataRequestAccepted> export(@PathVariable String deviceId,
                                                        @RequestBody(required = false) Dto.ExportReq req) {
        return ResponseEntity.accepted().body(service.requestExport(AuthContext.userId(), deviceId, req));
    }

    /** 异步删除 L1/L3 区间数据；告警与安全日志不动 */
    @DeleteMapping("/devices/{deviceId}/data")
    public ResponseEntity<Vo.DataRequestAccepted> deleteData(
            @PathVariable String deviceId,
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) java.time.LocalDate from,
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) java.time.LocalDate to) {
        return ResponseEntity.accepted().body(service.requestDelete(AuthContext.userId(), deviceId, from, to));
    }

    @GetMapping("/data-requests/{requestId}")
    public Vo.DataRequestItem get(@PathVariable String requestId) {
        return service.get(AuthContext.userId(), requestId);
    }

    /** 下载导出的 JSON；只有申请人或设备 owner 能拿 */
    @GetMapping("/data-requests/{requestId}/file")
    public ResponseEntity<Resource> download(@PathVariable String requestId) {
        Path file = service.fileOf(AuthContext.userId(), requestId);
        Resource resource = new FileSystemResource(file);
        return ResponseEntity.ok()
                .contentType(MediaType.APPLICATION_JSON)
                .header(HttpHeaders.CONTENT_DISPOSITION,
                        "attachment; filename=\"" + requestId + ".json\"")
                .body(resource);
    }
}
