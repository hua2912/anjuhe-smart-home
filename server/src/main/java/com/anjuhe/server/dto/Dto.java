package com.anjuhe.server.dto;

import java.math.BigDecimal;
import java.time.LocalDate;

import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

/**
 * 请求体。全部用 record + jakarta validation，
 * 校验失败由 GlobalExceptionHandler 统一转 400 INVALID_PARAM。
 */
public final class Dto {

    private Dto() {
    }

    private static final String PHONE_RE = "^1\\d{10}$";

    public record SendCodeReq(
            @NotBlank(message = "请填写手机号")
            @Pattern(regexp = PHONE_RE, message = "请填写 11 位手机号") String phone) {
    }

    public record VerifyReq(
            @NotBlank(message = "请填写手机号")
            @Pattern(regexp = PHONE_RE, message = "请填写 11 位手机号") String phone,
            @NotBlank(message = "请填写验证码")
            @Pattern(regexp = "^\\d{6}$", message = "请填写 6 位验证码") String code) {
    }

    public record RegisterReq(
            @NotBlank(message = "请填写手机号")
            @Pattern(regexp = PHONE_RE, message = "请填写 11 位手机号") String phone,
            @NotBlank(message = "请填写验证码")
            @Pattern(regexp = "^\\d{6}$", message = "请填写 6 位验证码") String code,
            @NotBlank(message = "请填写您的称呼")
            @Size(min = 1, max = 12, message = "称呼 1~12 个字") String nickname) {
    }

    public record AddDeviceReq(
            @NotBlank(message = "请填写设备 ID")
            @Size(min = 8, max = 62, message = "设备 ID 8~62 位") String deviceId,
            @NotBlank(message = "请填写设备名称")
            @Size(max = 20, message = "设备名称最多 20 字") String displayName,
            @Size(max = 20, message = "安装位置最多 20 字") String installLocation) {
    }

    /**
     * 给已添加的设备改名 / 改安装位置（仅 owner）。
     *
     * <p>两个字段都可选：只传一个就只改一个。
     * 设备名是给家里人看的（「爸妈家」），安装位置是给上门的人看的（「客厅电视柜」）。
     */
    public record UpdateDeviceReq(
            @Size(max = 20, message = "设备名称最多 20 字") String displayName,
            @Size(max = 20, message = "安装位置最多 20 字") String installLocation) {
    }

    /**
     * 更新老人档案（家属 / owner）。
     *
     * <p>三个字段都是可选的：只传要改的那个，其余保持原值。
     * {@code elderAddress} 由客户端拼成「小区 · 楼栋门牌」—— 只写门牌，上门的人找不到地方。
     */
    public record UpdateElderReq(
            @Size(max = 20, message = "老人称呼最多 20 字") String elderName,
            @Size(max = 60, message = "住址最多 60 字（小区 + 楼栋门牌）") String elderAddress,
            @Size(max = 20, message = "联系电话最多 20 字") String elderPhone) {
    }

    /**
     * 改传感器名字 / 安装位置（仅 owner）。
     *
     * <p>传感器本身由服务端按上报建档，客户端只能改这两项 —— 不能新增，
     * 否则「一个终端 + 多个传感器」就变成了随便编。
     */
    public record UpdateSensorReq(
            @Size(max = 20, message = "传感器名字最多 20 字") String displayName,
            @Size(max = 20, message = "安装位置最多 20 字") String installLocation) {
    }

    /**
     * 登记一台外部独立传感器（家属 owner）。
     *
     * <p>只让人填「叫什么、装在哪」——类型固定是人体感应，key 与 token 由服务端生成。
     * 让客户端传 key 的话，就能把 {@code presence_ext} 写成 {@code door}，
     * 把一颗人体传感器伪装成门磁去影响「门开着」这类判定。
     */
    public record ExtSensorReq(
            @Size(max = 20, message = "传感器名字最多 20 字") String displayName,
            @Size(max = 20, message = "安装位置最多 20 字") String installLocation) {
    }

    /**
     * 外部传感器上报（设备端调用，<b>不带登录态</b>，只靠 header 里的 token 认身份）。
     *
     * <p>{@code presence} 只接受 ON / OFF。刻意不开放"任意字段"：
     * 外部设备一旦能写温度、可燃气，就能伪造环境告警，把真实险情淹掉。
     */
    public record ExtReportReq(
            @NotBlank(message = "缺少 presence") String presence) {
    }

    public record InviteReq(
            @NotBlank(message = "请填写手机号")
            @Pattern(regexp = PHONE_RE, message = "请填写 11 位手机号") String phone,
            @NotBlank(message = "请选择角色") String role) {
    }

    public record AckReq(@Size(max = 200, message = "备注最多 200 字") String note) {
    }

    /** result 必填，5 选 1（§8.4 误报必须选实际情况） */
    public record ClearReq(
            @NotBlank(message = "请选择处置结果") String result,
            @Size(max = 200, message = "备注最多 200 字") String remark) {
    }

    public record ConsentReq(
            @NotBlank(message = "请指定同意主体") String subject,
            @NotBlank(message = "请指定同意或撤回") String action,
            @NotBlank(message = "请指定确认方式") String method) {
    }

    /**
     * 设置设备阈值（温度上限 / 湿度上限 / 可燃气上限）。
     *
     * <p>三个值都必填 —— 只改一个也要把另外两个带上，避免「部分更新」在设备端
     * 落到一半时出现新旧混搭。范围校验在 Service 里做（要回中文提示）。
     */
    public record ThresholdReq(BigDecimal tempHigh, BigDecimal humiHigh, BigDecimal gasHigh) {
    }

    /**
     * 导出工单（§8.2）。区间不传表示全部可导出范围。
     *
     * <p>{@code format} 目前只实现 json：csv 要处理 24 维数组、JSON 证据字段的转义，
     * 演示环境没有必要，收到 csv 会明确回 400 而不是偷偷给一份 json。
     */
    public record ExportReq(
            String format,
            LocalDate from,
            LocalDate to) {
    }

    /** 本地模拟上报：替代 IoTDA AMQP，答辩现场不依赖外网。字段名与固件 12 个属性逐字一致 */
    public record MockReportReq(
            String deviceId,
            BigDecimal temperature,
            BigDecimal humidity,
            BigDecimal illumination,
            BigDecimal gas,
            String presence,
            BigDecimal accelX,
            BigDecimal accelY,
            BigDecimal accelZ,
            String fallStatus,
            String k3Status,
            String doorStatus) {
    }
}
