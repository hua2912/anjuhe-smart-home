package com.anjuhe.server.service;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Map;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

import com.anjuhe.server.common.TimeUtil;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;

/**
 * 简报的大模型生成（FR-10，DeepSeek 走 OpenAI 兼容协议）。
 *
 * <h3>为什么要它，又为什么不能全靠它</h3>
 * 模板能保证「有内容、不撒谎」，但读起来像对账单；大模型能把同样的事实说成人话。
 * 可大模型会编——所以这里<b>只喂聚合事实</b>，并在系统提示里硬性禁止推测疾病、禁止出现阈值。
 *
 * <h3>三条安全边界</h3>
 * <ol>
 *   <li><b>不传隐私</b>：只传活动次数、首末时间、夜间起身、告警类型计数、离线分钟、基线偏差；
 *       姓名、住址、电话、原始读数一概不出门；</li>
 *   <li><b>失败即回落</b>：超时、401、额度用尽、返回内容长度不对 —— 任何一种都返回 null，
 *       调用方保留模板正文，source 如实写 {@code template}，绝不出现空简报；</li>
 *   <li><b>不记 key</b>：日志只记状态码与截断后的响应体，Authorization 头不入日志。</li>
 * </ol>
 */
@Service
public class LlmBriefingService {

    private static final Logger log = LoggerFactory.getLogger(LlmBriefingService.class);

    /** 正文允许的区间：低于 60 字说明模型没好好写，高于 400 字用户在手机上读不完 */
    private static final int MIN_CHARS = 60;
    private static final int MAX_CHARS = 400;

    private static final String SYSTEM_PROMPT = """
            你是一位居家养老照护助手，为独居老人的子女写一段当天简报。
            必须遵守：
            1. 只能使用用户给出的事实，不得编造数字，不得推测疾病或做任何诊断；
            2. 不出现温度/湿度/气体浓度等具体阈值，不出现健康评分、风险评分；
            3. 写成一段自然白话，150~300 个汉字；不要标题、列表、Markdown、表情符号；
            4. 顺序：先概括整体是否平稳，再讲活动与提醒，最后给一句具体可执行的建议；
            5. 如果事实显示设备离线，要明确指出可能存在监测空档，并提醒确认电源与网络；
            6. 如果某项事实缺失（例如没有活动记录），如实说没有记录，不要猜。
            """;

    private final boolean enabled;
    private final String baseUrl;
    private final String model;
    private final String apiKey;
    private final int timeoutSec;
    private final ObjectMapper json;
    private final HttpClient http;

    public LlmBriefingService(@Value("${anjuhe.llm.enabled:false}") boolean enabled,
                              @Value("${anjuhe.llm.base-url:https://api.deepseek.com}") String baseUrl,
                              @Value("${anjuhe.llm.model:deepseek-chat}") String model,
                              @Value("${anjuhe.llm.api-key:}") String apiKey,
                              @Value("${anjuhe.llm.timeout-sec:15}") int timeoutSec,
                              ObjectMapper json) {
        this.enabled = enabled;
        this.baseUrl = baseUrl;
        this.model = model;
        this.apiKey = apiKey == null ? "" : apiKey.trim();
        this.timeoutSec = timeoutSec;
        this.json = json;
        this.http = HttpClient.newBuilder()
                .connectTimeout(Duration.ofSeconds(5))
                .build();
        if (available()) {
            log.info("简报 LLM 已启用：model={} base={}", model, baseUrl);
        } else {
            log.info("简报 LLM 未启用（无 key 或 enabled=false），使用规则模板");
        }
    }

    /** 配置齐全才认为可用：光开 enabled 没填 key 不算 */
    public boolean available() {
        return enabled && !apiKey.isEmpty();
    }

    public String modelName() {
        return model;
    }

    /**
     * 生成正文；任何异常都返回 null，由调用方回落模板。
     *
     * @param facts 只含聚合事实，不含任何可识别个人的字段
     */
    public String compose(Facts facts) {
        if (!available()) {
            return null;
        }
        try {
            String body = buildBody(facts);
            HttpRequest req = HttpRequest.newBuilder(URI.create(trimSlash(baseUrl) + "/chat/completions"))
                    .timeout(Duration.ofSeconds(timeoutSec))
                    .header("Content-Type", "application/json")
                    // key 只进请求头，不进日志
                    .header("Authorization", "Bearer " + apiKey)
                    .POST(HttpRequest.BodyPublishers.ofString(body, StandardCharsets.UTF_8))
                    .build();
            HttpResponse<String> resp = http.send(req,
                    HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            if (resp.statusCode() != 200) {
                log.warn("LLM 返回 {}，回落模板：{}", resp.statusCode(), abbreviate(resp.body()));
                return null;
            }
            JsonNode root = json.readTree(resp.body());
            JsonNode content = root.path("choices").path(0).path("message").path("content");
            String text = content.isMissingNode() || content.isNull() ? null : content.asText();
            String cleaned = clean(text);
            if (cleaned == null) {
                log.warn("LLM 返回内容不合规（长度/空），回落模板");
                return null;
            }
            JsonNode usage = root.path("usage").path("total_tokens");
            log.info("LLM 简报生成成功 {} 字，tokens={}", cleaned.codePointCount(0, cleaned.length()),
                    usage.isMissingNode() ? "?" : usage.asText());
            return cleaned;
        } catch (Exception e) {
            // 超时 / DNS / 证书 / JSON 解析：一律回落，不让简报为空
            log.warn("LLM 调用失败，回落模板：{}", e.toString());
            return null;
        }
    }

    private String buildBody(Facts f) {
        ObjectNode facts = json.createObjectNode();
        facts.put("date", TimeUtil.todayCn().toString());
        facts.put("activityCount", f.activityCount());
        facts.put("firstActive", f.firstActive());
        facts.put("lastActive", f.lastActive());
        facts.put("nightWakeups", f.nightWakeups());
        facts.put("alertTotal", f.alertTotal());
        ObjectNode types = facts.putObject("alertsByType");
        if (f.alertTypes() != null) {
            f.alertTypes().forEach((k, v) -> types.put(label(k), v == null ? 0 : v));
        }
        facts.put("offlineMinutes", f.offlineMinutes());
        if (f.baselinePct() != null) {
            facts.put("activityVsBaselinePct", f.baselinePct());
        } else {
            facts.putNull("activityVsBaselinePct");
        }

        ObjectNode body = json.createObjectNode();
        body.put("model", model);
        // 温度低一点：这是照护记录，不是创意写作
        body.put("temperature", 0.3);
        body.put("max_tokens", 600);
        ArrayNode messages = body.putArray("messages");
        ObjectNode sys = messages.addObject();
        sys.put("role", "system");
        sys.put("content", SYSTEM_PROMPT);
        ObjectNode usr = messages.addObject();
        usr.put("role", "user");
        usr.put("content", "以下是今天的全部事实（JSON）：\n" + facts.toPrettyString());
        return body.toString();
    }

    /** 清洗：去掉换行/引号/多余空白；长度不合规返回 null */
    private String clean(String raw) {
        if (raw == null) {
            return null;
        }
        String t = raw.replace("\r", "")
                .replace("\n", " ")
                .replaceAll("\\s{2,}", " ")
                .trim();
        if (t.startsWith("\"") && t.endsWith("\"") && t.length() > 2) {
            t = t.substring(1, t.length() - 1).trim();
        }
        int len = t.codePointCount(0, t.length());
        if (len < MIN_CHARS || len > MAX_CHARS) {
            return null;
        }
        return t;
    }

    private static String trimSlash(String s) {
        String t = s == null ? "" : s.trim();
        while (t.endsWith("/")) {
            t = t.substring(0, t.length() - 1);
        }
        return t;
    }

    private static String abbreviate(String s) {
        if (s == null) {
            return "";
        }
        String t = s.replace("\n", " ");
        return t.length() > 160 ? t.substring(0, 160) + "…" : t;
    }

    /** 与《北向接口设计.md》§8.13 的七类一致；给模型看中文，避免它把 ENV_ABNORMAL 理解错 */
    private static String label(String type) {
        return switch (type) {
            case "FALL" -> "跌倒";
            case "SOS" -> "紧急求助";
            case "GAS_SMOKE" -> "烟雾或可燃气体";
            case "ENV_ABNORMAL" -> "环境异常";
            case "DEVICE_OFFLINE" -> "设备离线";
            case "NO_ACTIVITY" -> "长时间无活动";
            case "BASELINE_DRIFT" -> "活动量下降";
            default -> "其他";
        };
    }

    /** 喂给模型的聚合事实（刻意不含姓名/住址/电话/原始读数） */
    public record Facts(int activityCount, String firstActive, String lastActive, int nightWakeups,
                        int alertTotal, Map<String, Integer> alertTypes, int offlineMinutes,
                        Integer baselinePct) {
    }
}
