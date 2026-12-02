package com.anjuhe.server.vo;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Map;

import com.fasterxml.jackson.databind.JsonNode;

/**
 * 响应体。字段名与《北向接口设计.md》逐字对齐。
 * 全局 non_null：值为 null 的字段不会出现在 JSON 里 ——
 * 角色裁剪就是靠把 sensors 等字段置 null 实现的（服务端裁剪，不是前端隐藏）。
 */
public final class Vo {

    private Vo() {
    }

    // ---------- 账号 ----------

    /** phone 是**完整手机号**（需求方要求界面不再打码），不再下发 138****0000 这种掩码值 */
    public record User(long id, String nickname, String phone) {
    }

    public record Login(String token, long expiresIn, boolean needProfile, User user) {
    }

    public record DeviceBrief(String deviceId, String displayName, String role) {
    }

    public record Me(long id, String nickname, String phone, List<DeviceBrief> devices) {
    }

    // ---------- 设备 ----------

    /**
     * 设备条目。
     * elder* 三个字段是「老人信息」，App 里所有出现老人姓名/住址/电话的地方都读它，
     * 不允许客户端再写死 —— 换一位老人只需要改库，不用重发版。
     * 生产环境应把这三个字段移到 {@code elder_profile}（字段级加密），此处为演示简化。
     */
    public record DeviceItem(String deviceId, String displayName, String installLocation,
                             String elderName, String elderAddress, String elderPhone,
                             String role, boolean owner, String bindState, boolean online,
                             int homeLevel, OffsetDateTime lastSeenAt) {
    }

    public record DeviceList(List<DeviceItem> items) {
    }

    /**
     * 终端（开发板）下的一个传感器。
     *
     * <p>{@code online} <b>逐条算</b>：板载的跟随终端（没有独立心跳，板子断了它们全收不到数据），
     * 外部独立传感器（{@code external=true}）看自己的 {@code last_seen_at} —— 它不接板子，
     * 板子离线不影响它上报。
     *
     * <p>{@code lastReading} 是「给人看的最近读数」字符串，没有数据时为 null。
     */
    public record SensorItem(String sensorKey, String type, String name, String location,
                             boolean online, String lastReading, OffsetDateTime lastSeenAt,
                             boolean external) {
    }

    public record SensorList(String deviceId, boolean online, List<SensorItem> items) {
    }

    /** 登记一台外部传感器的结果：token <b>只在这里返回一次</b>，之后库里只有密文般的随机串 */
    public record ExtSensorCreated(String deviceId, String sensorKey, String name, String token,
                                   String ingestPath) {
    }

    /** 外部传感器一次上报的回执 */
    public record ExtIngestResult(String deviceId, String sensorKey, String reading,
                                  OffsetDateTime lastSeenAt, OffsetDateTime lastActiveAt) {
    }

    /** 邀请/接受结果 */
    public record BindingResult(long bindingId, String status) {
    }

    /** 设备成员（owner 管理用）；phone 恒为 null，服务端不再下发号码 */
    public record BindingMember(long bindingId, long userId, String nickname, String phone,
                                String role, boolean owner, String state) {
    }

    public record BindingList(List<BindingMember> items) {
    }

    /** 我收到的待接受邀请 */
    public record Invitation(long bindingId, String deviceId, String deviceName, String role) {
    }

    public record InvitationList(List<Invitation> items) {
    }

    public record HomeStatus(int level, String reason, OffsetDateTime since) {
    }

    public record Accel(BigDecimal x, BigDecimal y, BigDecimal z) {
    }

    public record Sensors(BigDecimal temperature, BigDecimal humidity, BigDecimal illumination, BigDecimal gas,
                          String presence, BigDecimal accelMag, Accel accel,
                          String fallStatus, String k3Status, String doorStatus) {
    }

    public record ActiveAlert(long id, String type, int level, String state, OffsetDateTime triggeredAt) {
    }

    public record Shadow(String deviceId, boolean online, OffsetDateTime updatedAt,
                         HomeStatus homeStatus, Sensors sensors, ActiveAlert activeAlert) {
    }

    // ---------- 告警 ----------

    /**
     * 一条告警。
     *
     * <p>{@code deviceClearedAt} 与 {@code state} 是<b>两件事</b>，别混：
     * <ul>
     *   <li>{@code state=CLEARED}：<b>人</b>填了处置结果，事件才算处理完；</li>
     *   <li>{@code deviceClearedAt != null}：<b>现场</b>不再危险（老人按 K3 取消 / 读数回落），
     *       但没人跟进过 —— 事件仍然留在「待处置」，等家属确认。</li>
     * </ul>
     * 前端「待处置 / 已处置」分段只看 {@code state}；
     * 列表里再用 {@code deviceClearedAt} 打一个「现场已解除」的标。
     */
    public record AlertItem(long id, String type, int level, String state, String source, String summary,
                            OffsetDateTime triggeredAt, OffsetDateTime receivedAt, boolean deliveredLate,
                            Integer durationSec, OffsetDateTime ackedAt, OffsetDateTime closedAt,
                            String clearResult, OffsetDateTime deviceClearedAt,
                            /** 环境告警的具体原因：gas / temp / humi（老固件没有这个字段时为 null） */
                            String cause) {
    }

    public record EventsPage(List<AlertItem> items, String nextCursor, OffsetDateTime serverTime) {
    }

    public record AckItem(String action, String role, String by, OffsetDateTime at) {
    }

    public record AlertDetail(long id, String type, int level, String state, String source, String summary,
                              OffsetDateTime triggeredAt, OffsetDateTime receivedAt, boolean deliveredLate,
                              JsonNode evidence, List<AckItem> acks, OffsetDateTime deviceClearedAt,
                              String cause) {
    }

    public record AckResult(String state, OffsetDateTime ackedAt) {
    }

    public record ClearResult(String state, OffsetDateTime closedAt) {
    }

    public record LogItem(long id, Long eventId, String type, String summary, OffsetDateTime closedAt) {
    }

    public record LogsPage(List<LogItem> items, String nextCursor) {
    }

    // ---------- 统计 ----------

    public record StatsItem(LocalDate statDate, int activityCount, List<Integer> hourDist,
                            String firstActive, String lastActive, int nightWakeups, BigDecimal momChange) {
    }

    public record StatsPage(LocalDate from, LocalDate to, List<StatsItem> items) {
    }

    public record Report(String periodFrom, String periodTo, BigDecimal avgActivityPerDay, String trend,
                         BigDecimal trendPct, int alertTotal, Object byType, Object baselineCompare) {
    }

    // ---------- 周报 / 月报（§5.2，字段名与设计文档逐字对齐） ----------

    public record ReportPeriod(LocalDate from, LocalDate to) {
    }

    public record ReportAlertCount(int total, Map<String, Integer> byType) {
    }

    public record ReportBaseline(String phase, BigDecimal deltaPct, boolean drift) {
    }

    /**
     * 周报 / 月报。{@code trend} 只有 STABLE / UP / DOWN 三值，
     * {@code trendPct} 是「本期日均 vs 上一期日均」的环比；上一期没有数据时为 null。
     */
    public record PeriodReport(ReportPeriod period, BigDecimal avgActivityPerDay, String trend,
                               BigDecimal trendPct, ReportAlertCount alertCount,
                               ReportBaseline baselineCompare, List<String> highlights) {
    }

    // ---------- 数据权利工单（§8.2 ~ §8.4） ----------

    /** 202 受理结果：只回工单号与状态，真正的导出在后台跑 */
    public record DataRequestAccepted(String requestId, String status) {
    }

    /** 工单详情；{@code downloadUrl} 只在 EXPORT 且 DONE 时有值 */
    public record DataRequestItem(String requestId, String type, String status,
                                  OffsetDateTime createdAt, OffsetDateTime finishedAt,
                                  String downloadUrl) {
    }

    // ---------- 简报 / 基线 ----------

    public record Briefing(LocalDate date, String source, JsonNode metrics, String text, OffsetDateTime generatedAt) {
    }

    /**
     * 设备阈值。
     *
     * <p>{@code tempHigh/humiHigh/gasHigh} 是家属设的期望值；
     * {@code applied*} 是设备回报的实际生效值 —— 两者可能不同（设备离线 / 刚重启回默认），
     * App 必须把差异显式画出来，不能只显示期望值骗自己。
     */
    public record ThresholdItem(BigDecimal tempHigh, BigDecimal humiHigh, BigDecimal gasHigh,
                                BigDecimal appliedTempHigh, BigDecimal appliedHumiHigh,
                                BigDecimal appliedGasHigh,
                                String status, String lastError,
                                OffsetDateTime updatedAt, OffsetDateTime appliedAt,
                                boolean channelReady,
                                /* 服务端环境告警是否已按"期望值"判定：下发失败时云端仍然生效，
                                   避免「App 说 40℃、告警却按 35℃ 判」这种两头不一致 */
                                boolean cloudJudge) {
    }

    /** 历史简报列表：新的在前，一次最多 60 条 */
    public record BriefingPage(List<Briefing> items) {
    }

    public record Warmup(LocalDate start, int days, int elapsedDays) {
    }

    public record BaselineCurrent(BigDecimal baselineValue, OffsetDateTime lastUpdateAt) {
    }

    public record Drift(boolean flag, BigDecimal deltaPct) {
    }

    public record Baseline(String phase, Warmup warmup, BaselineCurrent current, Drift drift, String note) {
    }

    // ---------- 隐私 ----------

    public record ConsentItem(String subject, String action, String method, Long confirmedBy, OffsetDateTime createdAt) {
    }

    public record ConsentPage(List<ConsentItem> items) {
    }

    /** 访问记录：谁在什么时候看过这户人家的数据（FR-11.4 可追溯） */
    public record AccessLogItem(String role, String actor, String method, String api,
                                boolean denied, OffsetDateTime at) {
    }

    public record AccessLogPage(List<AccessLogItem> items) {
    }

    // ---------- 系统 ----------

    public record Health(String status, boolean db, OffsetDateTime time) {
    }

    public record MockResult(String deviceId, boolean alertRaised, String alertType, String message) {
    }

    /** 定时任务手动触发的返回（演示用接口） */
    public record JobResult(String job, boolean triggered, String message, OffsetDateTime at) {
        public JobResult(String job, boolean triggered, String message) {
            this(job, triggered, message, OffsetDateTime.now(ZoneOffset.UTC));
        }
    }
}
