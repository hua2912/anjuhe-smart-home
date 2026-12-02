package com.anjuhe.server.service;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;

import org.springframework.stereotype.Service;

import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.repo.AlertRepo;
import com.anjuhe.server.repo.CareRepo;
import com.anjuhe.server.vo.Vo;

/**
 * 周报 / 月报（《北向接口设计.md》§5.2）。
 *
 * <h3>口径</h3>
 * <ul>
 *   <li>周报 = 最近 7 天（含今天），月报 = 最近 30 天；</li>
 *   <li><b>日均按自然天数除</b>，不是按「有数据的天数」除 —— 设备离线三天，
 *       日均就该被拉低，那才是真实的活动水平。按有数据的天数除会把异常藏起来；</li>
 *   <li>趋势 = 本期日均 vs <b>等长上一期</b>（前 7 / 前 30 天）；
 *       上一期为 0（刚上电）时不编造百分比，{@code trendPct} 给 null、趋势 STABLE；</li>
 *   <li>告警按 {@code triggered_at} 落在区间内统计，按类型分组；</li>
 *   <li>基线直接读 {@code baseline_state}（只读，§8.8），没有记录就是 WARMUP。</li>
 * </ul>
 */
@Service
public class ReportService {

    private static final DateTimeFormatter MD = DateTimeFormatter.ofPattern("MM-dd");
    /** 变化超过 ±10% 才算 UP / DOWN，否则 STABLE —— 日间正常波动不该被说成"变好/变差" */
    private static final BigDecimal TREND_THRESHOLD = new BigDecimal("0.10");

    private final AlertRepo alertRepo;
    private final CareRepo careRepo;
    private final AccessService access;

    public ReportService(AlertRepo alertRepo, CareRepo careRepo, AccessService access) {
        this.alertRepo = alertRepo;
        this.careRepo = careRepo;
        this.access = access;
    }

    public Vo.PeriodReport weekly(long userId, String deviceId, LocalDate date) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        LocalDate to = date != null ? date : TimeUtil.todayCn();
        return build(deviceId, to.minusDays(6), to, 7);
    }

    public Vo.PeriodReport monthly(long userId, String deviceId, LocalDate date) {
        access.requireRoles(userId, deviceId, AccessService.CARE_ROLES);
        LocalDate to = date != null ? date : TimeUtil.todayCn();
        return build(deviceId, to.minusDays(29), to, 30);
    }

    private Vo.PeriodReport build(String deviceId, LocalDate from, LocalDate to, int days) {
        List<AlertRepo.StatRow> rows = alertRepo.statsDaily(deviceId, from, to);

        long activitySum = 0;
        int nightSum = 0;
        AlertRepo.StatRow busiest = null;
        for (AlertRepo.StatRow r : rows) {
            activitySum += r.activityCount();
            nightSum += r.nightWakeups();
            if (r.activityCount() > 0 && (busiest == null || r.activityCount() > busiest.activityCount())) {
                busiest = r;
            }
        }
        BigDecimal avg = BigDecimal.valueOf(activitySum)
                .divide(BigDecimal.valueOf(days), 1, RoundingMode.HALF_UP);

        // 上一期等长区间：没有数据就不给趋势（不能拿 0 当分母编一个 +100%）
        LocalDate prevTo = from.minusDays(1);
        LocalDate prevFrom = prevTo.minusDays(days - 1L);
        List<AlertRepo.StatRow> prevRows = alertRepo.statsDaily(deviceId, prevFrom, prevTo);
        long prevSum = 0;
        for (AlertRepo.StatRow r : prevRows) {
            prevSum += r.activityCount();
        }
        BigDecimal trendPct = null;
        String trend = "STABLE";
        if (prevSum > 0) {
            BigDecimal prevAvg = BigDecimal.valueOf(prevSum)
                    .divide(BigDecimal.valueOf(days), 1, RoundingMode.HALF_UP);
            trendPct = avg.subtract(prevAvg)
                    .divide(prevAvg, 3, RoundingMode.HALF_UP);
            if (trendPct.compareTo(TREND_THRESHOLD) > 0) {
                trend = "UP";
            } else if (trendPct.compareTo(TREND_THRESHOLD.negate()) < 0) {
                trend = "DOWN";
            }
        }

        Map<String, Integer> byType = alertRepo.countByType(deviceId,
                from.atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime(),
                to.plusDays(1).atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime());
        int total = 0;
        for (Integer n : byType.values()) {
            total += n == null ? 0 : n;
        }

        CareRepo.BaselineRow b = careRepo.baseline(deviceId);
        Vo.ReportBaseline baseline = new Vo.ReportBaseline(
                b == null ? "WARMUP" : b.phase(),
                b == null ? null : b.deltaPct(),
                b != null && b.driftFlag());

        return new Vo.PeriodReport(new Vo.ReportPeriod(from, to), avg, trend, trendPct,
                new Vo.ReportAlertCount(total, byType), baseline,
                highlights(busiest, nightSum, total, byType));
    }

    /**
     * 给家属看的 2~3 句话，不做"健康评分"这类没有依据的结论。
     * 只陈述事实：哪天动得多、夜里起了几次、最多的告警是什么。
     */
    private List<String> highlights(AlertRepo.StatRow busiest, int nightSum, int total,
                                    Map<String, Integer> byType) {
        List<String> out = new ArrayList<>();
        if (busiest != null) {
            out.add(busiest.statDate().format(MD) + " 活动最多（" + busiest.activityCount() + " 次）");
        }
        if (nightSum > 0) {
            out.add("夜间起身共 " + nightSum + " 次");
        }
        if (total > 0) {
            // 取最多的那一类，同数时按类型名稳定排序，避免每次刷新顺序乱跳
            Map.Entry<String, Integer> top = byType.entrySet().stream()
                    .filter(e -> e.getValue() != null && e.getValue() > 0)
                    .sorted(Comparator.<Map.Entry<String, Integer>>comparingInt(Map.Entry::getValue)
                            .reversed().thenComparing(Map.Entry::getKey))
                    .findFirst().orElse(null);
            if (top != null) {
                out.add("共 " + total + " 条异常提醒，最多的是" + label(top.getKey()) + "（" + top.getValue() + " 条）");
            }
        }
        if (out.isEmpty()) {
            out.add("这段时间没有记录到活动，设备可能离线或家里长期无人");
        }
        return out.size() > 3 ? out.subList(0, 3) : out;
    }

    private String label(String type) {
        return switch (type) {
            case "FALL" -> "跌倒";
            case "SOS" -> "紧急求助";
            case "GAS_SMOKE" -> "烟雾 / 可燃气体";
            case "ENV_ABNORMAL" -> "环境异常";
            case "DEVICE_OFFLINE" -> "设备离线";
            case "NO_ACTIVITY" -> "长时间无活动";
            case "BASELINE_DRIFT" -> "活动量下降";
            default -> "其他异常";
        };
    }

    /** 仅供单元自测：把 LocalDate 区间换成 UTC 的 [from, to) */
    static LocalDateTime[] utcRange(LocalDate from, LocalDate to) {
        return new LocalDateTime[]{
                from.atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime(),
                to.plusDays(1).atStartOfDay(TimeUtil.CN).withZoneSameInstant(ZoneOffset.UTC).toLocalDateTime()
        };
    }
}
