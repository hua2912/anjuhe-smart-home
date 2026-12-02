package com.anjuhe.server.service;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.DataRequestRepo;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * 数据导出 / 删除（FR-11.5，接口契约见《北向接口设计.md》§8.2 ~ §8.4）。
 *
 * <h3>为什么是异步工单</h3>
 * 导出要扫 30 天的告警、统计、简报，还要落文件；删除要动四张表。
 * 同步做的话 App 会转圈十几秒，中间断网还会留下"删了一半"的错觉。
 * 所以：<b>先落单（PENDING）→ 后台跑 → 改 DONE/FAILED → WS 推 data_request.ready</b>。
 *
 * <h3>权限</h3>
 * 导出/删除只给 <b>GUARDIAN 且 owner</b>：老人自己不看 App（产品前提），
 * 网格员/物业更不该能导走一整户的数据。查询工单只给申请人本人或该设备 owner。
 *
 * <h3>删除边界（刻意不删的东西）</h3>
 * 只删 {@code sensor_sample} / {@code fall_sample} / {@code activity_daily} / {@code daily_briefing}。
 * <b>不删 {@code alert_event} / {@code alert_ack} / {@code safety_log}</b> ——
 * 安全日志是责任追溯凭证，"撤回同意"也不能把已经发生过的险情记录抹掉（§8.3 / §13）。
 */
@Service
public class DataRequestService {

    private static final Logger log = LoggerFactory.getLogger(DataRequestService.class);

    /** 导出文件放工作目录下的 exports/，与 logs/ 同级，便于演示时直接打开 */
    private static final String EXPORT_DIR = "exports";

    private final DataRequestRepo repo;
    private final DeviceRepo deviceRepo;
    private final AccessService access;
    private final AlertNotifyService notify;
    private final ObjectMapper json;

    public DataRequestService(DataRequestRepo repo, DeviceRepo deviceRepo, AccessService access,
                              AlertNotifyService notify, ObjectMapper json) {
        this.repo = repo;
        this.deviceRepo = deviceRepo;
        this.access = access;
        this.notify = notify;
        this.json = json;
    }

    // ---------------- 受理 ----------------

    public Vo.DataRequestAccepted requestExport(long userId, String deviceId, Dto.ExportReq req) {
        requireOwner(userId, deviceId);
        String format = req != null && req.format() != null ? req.format().toLowerCase() : "json";
        if (!"json".equals(format)) {
            throw ApiException.badRequest("INVALID_PARAM", "目前只支持导出 json");
        }
        LocalDate to = req != null && req.to() != null ? req.to() : TimeUtil.todayCn();
        LocalDate from = req != null && req.from() != null ? req.from() : to.minusDays(29);
        if (from.isAfter(to)) {
            throw ApiException.badRequest("INVALID_PARAM", "开始日期不能晚于结束日期");
        }
        String id = newId("exp_");
        repo.insert(id, deviceId, userId, "EXPORT", format, from, to);
        // 后台执行；用 commonPool 而不是 @Async，少一个需要 @EnableAsync 的隐式前提
        CompletableFuture.runAsync(() -> runExport(id, deviceId, from, to));
        return new Vo.DataRequestAccepted(id, "PENDING");
    }

    public Vo.DataRequestAccepted requestDelete(long userId, String deviceId, LocalDate from, LocalDate to) {
        requireOwner(userId, deviceId);
        LocalDate end = to != null ? to : TimeUtil.todayCn();
        LocalDate start = from != null ? from : end.minusDays(29);
        if (start.isAfter(end)) {
            throw ApiException.badRequest("INVALID_PARAM", "开始日期不能晚于结束日期");
        }
        String id = newId("del_");
        repo.insert(id, deviceId, userId, "DELETE", null, start, end);
        CompletableFuture.runAsync(() -> runDelete(id, deviceId, start, end));
        return new Vo.DataRequestAccepted(id, "PENDING");
    }

    public Vo.DataRequestItem get(long userId, String requestId) {
        DataRequestRepo.Row row = repo.find(requestId);
        if (row == null) {
            throw ApiException.notFound("REQUEST_NOT_FOUND", "工单不存在");
        }
        boolean mine = row.userId() != null && row.userId() == userId;
        if (!mine) {
            requireOwner(userId, row.deviceId());
        }
        String download = null;
        if ("EXPORT".equals(row.type()) && "DONE".equals(row.status())) {
            download = "/api/data-requests/" + requestId + "/file";
        }
        return new Vo.DataRequestItem(row.requestId(), row.type(), row.status(),
                TimeUtil.toCn(row.createdAt()), TimeUtil.toCn(row.finishedAt()), download);
    }

    /** 下载前取文件路径；不存在就 404，别把半份文件发出去 */
    public Path fileOf(long userId, String requestId) {
        DataRequestRepo.Row row = repo.find(requestId);
        if (row == null) {
            throw ApiException.notFound("REQUEST_NOT_FOUND", "工单不存在");
        }
        if (row.userId() == null || row.userId() != userId) {
            requireOwner(userId, row.deviceId());
        }
        if (!"DONE".equals(row.status()) || row.filePath() == null) {
            throw ApiException.notFound("REQUEST_NOT_READY", "文件还没生成好");
        }
        Path p = Paths.get(row.filePath());
        if (!Files.exists(p)) {
            throw ApiException.notFound("REQUEST_NOT_READY", "文件已被清理，请重新申请导出");
        }
        return p;
    }

    // ---------------- 后台执行 ----------------

    private void runExport(String requestId, String deviceId, LocalDate from, LocalDate to) {
        try {
            DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
            ObjectNode root = json.createObjectNode();
            root.put("requestId", requestId);
            root.put("deviceId", deviceId);
            root.put("exportedAt", TimeUtil.nowCn().toString());
            root.put("rangeFrom", from.toString());
            root.put("rangeTo", to.toString());
            if (d != null) {
                ObjectNode info = root.putObject("device");
                info.put("displayName", d.displayName());
                info.put("installLocation", d.installLocation());
                info.put("elderName", d.elderName());
                // 住址与电话属于隐私，导出给自己（owner）是数据权利的一部分，不裁剪
                info.put("elderAddress", d.elderAddress());
                info.put("elderPhone", d.elderPhone());
            }

            LocalDateTime fromUtc = utcStart(from);
            LocalDateTime toUtc = utcStart(to.plusDays(1));
            ArrayNode events = root.putArray("events");
            for (var e : repo.events(deviceId, fromUtc, toUtc)) {
                events.add(json.valueToTree(e));
            }
            ArrayNode stats = root.putArray("dailyStats");
            for (var s : repo.dailyStats(deviceId, from, to)) {
                stats.add(json.valueToTree(s));
            }
            ArrayNode briefs = root.putArray("briefings");
            for (var b : repo.briefings(deviceId, from, to)) {
                briefs.add(json.valueToTree(b));
            }
            // 说明边界：监护人不给原始时序（FR-11.4），导出里也不该有
            root.put("note", "按隐私规范不包含 sensor_sample / fall_sample 原始时序；告警记录不可删除");

            Path dir = Paths.get(EXPORT_DIR);
            Files.createDirectories(dir);
            Path file = dir.resolve(requestId + ".json").toAbsolutePath();
            Files.writeString(file, root.toPrettyString(), StandardCharsets.UTF_8);

            repo.markDone(requestId, file.toString());
            notify.dataRequestReady(deviceId, requestId, "DONE");
            log.info("导出完成 {} device={} 区间 {}~{} -> {}", requestId, deviceId, from, to, file);
        } catch (Exception e) {
            log.warn("导出失败 {} device={}：{}", requestId, deviceId, e.toString());
            repo.markFailed(requestId, e.toString());
            notify.dataRequestReady(deviceId, requestId, "FAILED");
        }
    }

    private void runDelete(String requestId, String deviceId, LocalDate from, LocalDate to) {
        try {
            LocalDateTime fromUtc = utcStart(from);
            LocalDateTime toUtc = utcStart(to.plusDays(1));
            int sensor = repo.deleteSensorSamples(deviceId, fromUtc, toUtc);
            int fall = repo.deleteFallSamples(deviceId, fromUtc, toUtc);
            int stats = repo.deleteDailyStats(deviceId, from, to);
            int briefs = repo.deleteBriefings(deviceId, from, to);
            repo.markDone(requestId, null);
            notify.dataRequestReady(deviceId, requestId, "DONE");
            log.info("删除完成 {} device={} 区间 {}~{}：sensor={} fall={} activity={} briefing={} "
                            + "（告警记录按 §8.3 保留）",
                    requestId, deviceId, from, to, sensor, fall, stats, briefs);
        } catch (Exception e) {
            log.warn("删除失败 {} device={}：{}", requestId, deviceId, e.toString());
            repo.markFailed(requestId, e.toString());
            notify.dataRequestReady(deviceId, requestId, "FAILED");
        }
    }

    // ---------------- 工具 ----------------

    /** 只允许「家属 + owner」导出/删除：网格员、物业、非 owner 的家属一律 403 */
    private void requireOwner(long userId, String deviceId) {
        UserRepo.BindingRow b = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(b.role()) || !b.owner()) {
            access.deny(userId, b.role(), deviceId, "NOT_DEVICE_OWNER");
        }
    }

    /** 北京时间某天 0 点 → 库里用的 UTC 墙钟 */
    private static LocalDateTime utcStart(LocalDate date) {
        return date.atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime();
    }

    private static String newId(String prefix) {
        return prefix + UUID.randomUUID().toString().replace("-", "").substring(0, 8);
    }
}
