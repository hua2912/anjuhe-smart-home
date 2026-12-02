package com.anjuhe.server.service;

import java.util.Arrays;
import java.util.Set;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.repo.UserRepo;

import jakarta.servlet.http.HttpServletRequest;

/**
 * 授权判定 + 越权审计。
 * 规则来源：《北向接口设计.md》§12 角色可见字段矩阵。
 * 原则：不依赖前端隐藏，服务端拒绝并留痕（FR-11.4）。
 */
@Service
public class AccessService {

    private static final Logger log = LoggerFactory.getLogger(AccessService.class);

    public static final String ELDER = "ELDER";
    public static final String GUARDIAN = "GUARDIAN";
    public static final String GRID = "GRID";
    public static final String PROPERTY = "PROPERTY";

    public static final Set<String> ALL = Set.of(ELDER, GUARDIAN, GRID, PROPERTY);
    /** 能看传感器明细、统计、简报、基线的角色 */
    public static final Set<String> CARE_ROLES = Set.of(ELDER, GUARDIAN);

    /**
     * 角色可见的告警类型矩阵（FR-11.4 最小必要）：
     * 网格员只看「需要上门」的三类（跌倒 / 求助 / 烟雾可燃气），物业只看消防类。
     * 老人与监护人不限制。
     *
     * <p>⚠️ 这是<b>唯一</b>出处：REST 过滤（{@code AlertService}）和 WebSocket 推送
     * （{@code AlertNotifyService}）都读这里，避免"接口挡住了、推送却漏出去"。
     */
    public static final Set<String> GRID_ALERT_TYPES = Set.of("FALL", "SOS", "GAS_SMOKE");
    public static final Set<String> PROPERTY_ALERT_TYPES = Set.of("GAS_SMOKE");

    /** 该角色能否看到这类告警；未知角色按最小必要处理为不可见 */
    public static boolean canSeeAlertType(String role, String type) {
        if (role == null || type == null) {
            return false;
        }
        return switch (role) {
            case GRID -> GRID_ALERT_TYPES.contains(type);
            case PROPERTY -> PROPERTY_ALERT_TYPES.contains(type);
            case ELDER, GUARDIAN -> true;
            default -> false;
        };
    }

    /** 该角色在这台设备上可见的告警类型集合；不限制返回 null（调用方保留原查询条件） */
    public static Set<String> visibleAlertTypes(String role) {
        return switch (role == null ? "" : role) {
            case GRID -> GRID_ALERT_TYPES;
            case PROPERTY -> PROPERTY_ALERT_TYPES;
            case ELDER, GUARDIAN -> null;
            default -> Set.of();
        };
    }

    private final UserRepo userRepo;

    public AccessService(UserRepo userRepo) {
        this.userRepo = userRepo;
    }

    /** 必须是该设备的成员，否则 403 并审计 */
    public UserRepo.BindingRow requireMember(long userId, String deviceId) {
        UserRepo.BindingRow binding = userRepo.binding(userId, deviceId);
        if (binding == null) {
            deny(userId, null, deviceId, "NOT_DEVICE_MEMBER");
        }
        return binding;
    }

    /** 角色必须在允许集合内 */
    public UserRepo.BindingRow requireRoles(long userId, String deviceId, Set<String> allowed) {
        UserRepo.BindingRow binding = requireMember(userId, deviceId);
        if (!allowed.contains(binding.role())) {
            deny(userId, binding.role(), deviceId, "FORBIDDEN_ROLE");
        }
        return binding;
    }

    public boolean hasRole(UserRepo.BindingRow binding, Set<String> allowed) {
        return binding != null && allowed.contains(binding.role());
    }

    /** 网格员/物业看到的设备名做脱敏别名（FR-11.4：不给住址与称谓） */
    public static String alias(String deviceId) {
        if (deviceId == null || deviceId.length() < 4) {
            return "设备";
        }
        return "设备-" + deviceId.substring(deviceId.length() - 4);
    }

    public void deny(long userId, String role, String deviceId, String code) {
        audit(userId, role, deviceId, code, "DENY");
        log.warn("authz denied: user={} role={} device={} code={}", userId, role, deviceId, code);
        throw ApiException.forbidden(code, "无权访问该设备的这项数据");
    }

    /**
     * 告警类型矩阵拒绝。
     *
     * <p>与角色越权一样必须留痕（FR-11.4「服务端拒绝并留痕」）：
     * 以前这里由 AlertService 直接 throw，审计表里看不到「网格员想看离线告警」这类尝试。
     */
    public void denyAlertType(long userId, String role, String deviceId) {
        audit(userId, role, deviceId, "FORBIDDEN_ALERT_TYPE", "DENY");
        log.warn("authz denied (alert type): user={} role={} device={}", userId, role, deviceId);
        throw ApiException.forbidden("FORBIDDEN_ROLE", "当前角色无权查看这类告警");
    }

    public void audit(long userId, String role, String deviceId, String api, String result) {
        HttpServletRequest req = currentRequest();
        userRepo.audit(userId, role, req == null ? "" : req.getMethod(),
                req == null ? api : req.getRequestURI(), deviceId, result,
                req == null ? "" : clientIp(req));
    }

    private HttpServletRequest currentRequest() {
        var attrs = RequestContextHolder.getRequestAttributes();
        return attrs instanceof ServletRequestAttributes sra ? sra.getRequest() : null;
    }

    private String clientIp(HttpServletRequest req) {
        String xf = req.getHeader("X-Forwarded-For");
        return (xf != null && !xf.isBlank()) ? xf.split(",")[0].trim() : req.getRemoteAddr();
    }

    /** 允许的角色集合快捷构造 */
    public static Set<String> roles(String... r) {
        return Set.copyOf(Arrays.asList(r));
    }
}
