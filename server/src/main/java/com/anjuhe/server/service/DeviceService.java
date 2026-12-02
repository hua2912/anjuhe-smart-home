package com.anjuhe.server.service;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.DeviceRepo;
import com.anjuhe.server.repo.SensorRepo;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;

/** 设备列表、绑定、影子（含角色字段裁剪） */
@Service
public class DeviceService {

    private final DeviceRepo deviceRepo;
    private final UserRepo userRepo;
    private final SensorRepo sensorRepo;
    private final AccessService access;

    /**
     * 访问记录节流：同一 (用户, 接口, 设备) 10 分钟内只写一条。
     * 不能每条都写 —— App 5 秒轮询一次，一天能刷出 1.7 万行审计。
     */
    private static final long AUDIT_INTERVAL_MS = 10 * 60 * 1000L;
    private final Map<String, Long> lastAudit = new ConcurrentHashMap<>();

    public DeviceService(DeviceRepo deviceRepo, UserRepo userRepo, SensorRepo sensorRepo,
                         AccessService access) {
        this.deviceRepo = deviceRepo;
        this.userRepo = userRepo;
        this.sensorRepo = sensorRepo;
        this.access = access;
    }

    public Vo.DeviceList list(long userId) {
        List<Vo.DeviceItem> items = new ArrayList<>();
        for (UserRepo.BindingRow b : userRepo.bindingsOf(userId)) {
            DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(b.deviceId());
            if (d == null || "REMOVED".equals(d.bindState())) {
                continue;
            }
            boolean careRole = AccessService.CARE_ROLES.contains(b.role());
            items.add(new Vo.DeviceItem(
                    d.deviceId(),
                    // GRID / PROPERTY 不给设备名与安装位置（FR-11.4 最小必要可见）
                    careRole ? d.displayName() : AccessService.alias(d.deviceId()),
                    careRole ? d.installLocation() : null,
                    // 非照护角色只拿到处置所需的最小字段；姓名/住址/电话不随设备列表下发
                    careRole ? d.elderName() : null,
                    careRole ? d.elderAddress() : null,
                    careRole ? d.elderPhone() : null,
                    b.role(), b.owner(), d.bindState(), d.online(), d.homeLevel(),
                    TimeUtil.toCn(d.lastSeenAt())));
        }
        return new Vo.DeviceList(items);
    }

    /**
     * 家属自行添加设备（§8.12）：设备必须先在云端上报过，否则等待首次上报。
     *
     * <p>⚠️ 必须拦住「知道 deviceId 就当家属」：
     * 自助添加只在设备<b>还没有 owner</b> 时允许（首发绑定）；
     * 已经有家属的设备，只能由 owner 邀请 —— deviceId 会印在盒子和控制台上，
     * 拿它就能看别人家告警的话，角色与权限那套就形同虚设。
     */
    @Transactional
    public Vo.DeviceItem add(long userId, Dto.AddDeviceReq req) {
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(req.deviceId());
        if (d == null) {
            throw ApiException.conflict("DEVICE_NOT_REPORTED",
                    "设备还没有上报过数据，请先给设备上电并完成一次配对");
        }
        if (userRepo.binding(userId, req.deviceId()) == null && hasOwner(req.deviceId())) {
            throw ApiException.forbidden("DEVICE_ALREADY_BOUND",
                    "这台设备已经绑定过家属，请让设备主人邀请你加入");
        }
        if (!userRepo.bindingExists(userId, req.deviceId(), AccessService.GUARDIAN)) {
            // 添加者自动成为 owner
            userRepo.insertBinding(userId, req.deviceId(), AccessService.GUARDIAN, true, "ACTIVE");
            deviceRepo.markBound(req.deviceId());
        }
        DeviceRepo.DeviceRow fresh = deviceRepo.findByDeviceId(req.deviceId());
        return new Vo.DeviceItem(fresh.deviceId(), fresh.displayName(), fresh.installLocation(),
                fresh.elderName(), fresh.elderAddress(), fresh.elderPhone(),
                AccessService.GUARDIAN, true, fresh.bindState(), fresh.online(), fresh.homeLevel(),
                TimeUtil.toCn(fresh.lastSeenAt()));
    }

    /** 移除设备：逻辑删，历史记录全部保留（§8.12 已向用户承诺「删设备 ≠ 删数据」） */
    @Transactional
    public void remove(long userId, String deviceId) {
        UserRepo.BindingRow b = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(b.role()) || !b.owner()) {
            access.deny(userId, b.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        userRepo.unbind(userId, deviceId);
        deviceRepo.markRemoved(deviceId);
    }

    /** 这台设备是否已经有生效的 owner（有主的设备不能被人自助认领） */
    private boolean hasOwner(String deviceId) {
        for (UserRepo.BindingMemberRow m : userRepo.membersOf(deviceId)) {
            if (m.owner() && m.unboundAt() == null && "ACTIVE".equals(m.state())) {
                return true;
            }
        }
        return false;
    }

    /** 给已添加的设备改名 / 改安装位置（仅 owner；网格员/物业看到的是别名，不受影响） */
    @Transactional
    public Vo.DeviceItem updateDevice(long userId, String deviceId, Dto.UpdateDeviceReq req) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        String name = blankToNull(req.displayName());
        String loc = blankToNull(req.installLocation());
        if (name == null && loc == null) {
            throw ApiException.badRequest("INVALID_PARAM", "请至少填写一项要更新的信息");
        }
        // 改位置前先记住旧值：传感器默认继承终端位置，要据此判断哪些需要跟着搬
        DeviceRepo.DeviceRow before = deviceRepo.findByDeviceId(deviceId);
        String oldLoc = before == null ? null : before.installLocation();
        deviceRepo.updateBasic(deviceId, name, loc);
        if (loc != null) {
            sensorRepo.followDeviceLocation(deviceId, oldLoc, loc);
        }
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        return new Vo.DeviceItem(d.deviceId(), d.displayName(), d.installLocation(),
                d.elderName(), d.elderAddress(), d.elderPhone(),
                AccessService.GUARDIAN, true, d.bindState(), d.online(), d.homeLevel(),
                TimeUtil.toCn(d.lastSeenAt()));
    }

    /**
     * 更新老人档案（老人称呼 / 住址 / 联系电话），仅设备 owner。
     *
     * <p>为什么必须落到服务端：这三项是<b>上门救援要用</b>的信息 ——
     * 以前 App 只写本地状态，换台手机、重装或另一个家属登录就全没了，
     * 网格员拿到的地址也就只有设备别名。住址由客户端拼成「小区 · 楼栋门牌」。
     */
    @Transactional
    public Vo.DeviceItem updateElder(long userId, String deviceId, Dto.UpdateElderReq req) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        String name = blankToNull(req.elderName());
        String addr = blankToNull(req.elderAddress());
        String phone = blankToNull(req.elderPhone());
        if (name == null && addr == null && phone == null) {
            throw ApiException.badRequest("INVALID_PARAM", "请至少填写一项要更新的信息");
        }
        deviceRepo.updateElder(deviceId, name, addr, phone);
        DeviceRepo.DeviceRow d = deviceRepo.findByDeviceId(deviceId);
        return new Vo.DeviceItem(d.deviceId(), d.displayName(), d.installLocation(),
                d.elderName(), d.elderAddress(), d.elderPhone(),
                AccessService.GUARDIAN, true, d.bindState(), d.online(), d.homeLevel(),
                TimeUtil.toCn(d.lastSeenAt()));
    }

    /** 空串视为「不修改」：前端把输入框清空时不应该把库里已有的值抹掉 */
    private static String blankToNull(String s) {
        if (s == null) {
            return null;
        }
        String t = s.trim();
        return t.isEmpty() ? null : t;
    }

    // ---------------- 邀请 / 成员管理 ----------------
    private static final Set<String> INVITABLE_ROLES =
            Set.of(AccessService.GUARDIAN, AccessService.GRID, AccessService.PROPERTY);

    /**
     * 邀请他人连接本机（§2.4）。
     *
     * <p>邀请<b>不直接生效</b>：先写 {@code PENDING_ACCEPT}，被邀请人主动接受后才 {@code ACTIVE}。
     * 这是"多人连同一块板"的唯一入口 —— 不能靠 App 本地选身份，也不能靠知道 deviceId。
     */
    @Transactional
    public Vo.BindingResult invite(long userId, String deviceId, Dto.InviteReq req) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        String role = req.role();
        if (!INVITABLE_ROLES.contains(role)) {
            throw ApiException.badRequest("INVALID_PARAM", "角色只能是 GUARDIAN / GRID / PROPERTY");
        }
        UserRepo.UserRow invitee = userRepo.findByPhone(req.phone());
        if (invitee == null) {
            throw ApiException.conflict("USER_NOT_FOUND", "该手机号还没有注册，请先让对方注册后再邀请");
        }
        if (invitee.id() == userId) {
            throw ApiException.badRequest("CANNOT_INVITE_SELF", "不能邀请自己");
        }

        UserRepo.BindingMemberRow existing = userRepo.anyBinding(invitee.id(), deviceId);
        if (existing != null && existing.unboundAt() == null) {
            throw ApiException.conflict("BINDING_EXISTS",
                    "PENDING_ACCEPT".equals(existing.state()) ? "已经邀请过，等待对方接受" : "该用户已经绑定这台设备");
        }
        if (existing != null) {
            userRepo.reInvite(existing.id(), role);
            return new Vo.BindingResult(existing.id(), "PENDING_ACCEPT");
        }
        long id = userRepo.insertBindingGetId(invitee.id(), deviceId, role, false, "PENDING_ACCEPT");
        return new Vo.BindingResult(id, "PENDING_ACCEPT");
    }

    /** 设备成员列表（仅 owner 可看） */
    public Vo.BindingList members(long userId, String deviceId) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        List<Vo.BindingMember> items = new ArrayList<>();
        for (UserRepo.BindingMemberRow m : userRepo.membersOf(deviceId)) {
            items.add(new Vo.BindingMember(m.id(), m.userId(), m.nickname(),
                    // 手机号不随成员列表下发（FR-11.4：日志与展示都不出完整号码）
                    null, m.role(), m.owner(), m.state()));
        }
        return new Vo.BindingList(items);
    }

    /** 移除成员或撤销邀请；不能解绑自己（避免把自己关在门外） */
    @Transactional
    public void unbindMember(long userId, String deviceId, long bindingId) {
        UserRepo.BindingRow self = access.requireMember(userId, deviceId);
        if (!AccessService.GUARDIAN.equals(self.role()) || !self.owner()) {
            access.deny(userId, self.role(), deviceId, "NOT_DEVICE_OWNER");
        }
        UserRepo.BindingMemberRow target = userRepo.bindingById(bindingId);
        if (target == null || !deviceId.equals(target.deviceId())) {
            throw ApiException.notFound("BINDING_NOT_FOUND", "这条绑定关系不存在");
        }
        if (target.userId() == userId) {
            throw ApiException.badRequest("CANNOT_UNBIND_SELF", "不能移除自己");
        }
        userRepo.unbindById(bindingId);
    }

    /** 我收到的待接受邀请 */
    public Vo.InvitationList invitations(long userId) {
        List<Vo.Invitation> items = new ArrayList<>();
        for (UserRepo.BindingMemberRow m : userRepo.pendingOf(userId)) {
            boolean careRole = AccessService.CARE_ROLES.contains(m.role());
            items.add(new Vo.Invitation(m.id(), m.deviceId(),
                    careRole ? m.displayName() : AccessService.alias(m.deviceId()), m.role()));
        }
        return new Vo.InvitationList(items);
    }

    /** 接受邀请：只有本人待接受的关系能生效 */
    @Transactional
    public Vo.BindingResult acceptInvitation(long userId, long bindingId) {
        UserRepo.BindingMemberRow m = userRepo.bindingById(bindingId);
        if (m == null || m.userId() != userId || !"PENDING_ACCEPT".equals(m.state())) {
            throw ApiException.notFound("INVITATION_NOT_FOUND", "邀请不存在或已处理");
        }
        userRepo.acceptBinding(bindingId, userId);
        return new Vo.BindingResult(bindingId, "ACTIVE");
    }

    /** 拒绝邀请：同样只写 unbound_at，行保留 */
    @Transactional
    public void declineInvitation(long userId, long bindingId) {
        UserRepo.BindingMemberRow m = userRepo.bindingById(bindingId);
        if (m == null || m.userId() != userId || !"PENDING_ACCEPT".equals(m.state())) {
            throw ApiException.notFound("INVITATION_NOT_FOUND", "邀请不存在或已处理");
        }
        userRepo.unbindById(bindingId);
    }

    public Vo.Shadow shadow(long userId, String deviceId) {
        UserRepo.BindingRow binding = access.requireMember(userId, deviceId);
        // 看影子 = 看老人家里「现在有没有人、多少度、燃气多少」，属于敏感读取，按 FR-11.4 留痕
        auditView(userId, binding.role(), deviceId, "GET /devices/{id}/shadow");

        DeviceRepo.ShadowRow s = deviceRepo.shadowOf(deviceId);
        if (s == null) {
            throw ApiException.notFound("DEVICE_NOT_FOUND", "设备不存在或尚未上报过数据");
        }
        DeviceRepo.HomeStatusRow h = deviceRepo.homeStatusOf(deviceId);
        DeviceRepo.ActiveAlertRow active = deviceRepo.activeAlertOf(deviceId);

        boolean careRole = AccessService.CARE_ROLES.contains(binding.role());

        Vo.Sensors sensors = null;
        if (careRole) {
            sensors = new Vo.Sensors(s.temperature(), s.humidity(), s.illumination(), s.gas(),
                    s.presence(), s.accelMag(),
                    new Vo.Accel(s.accelX(), s.accelY(), s.accelZ()),
                    s.fallStatus(), s.k3Status(), s.doorStatus());
        }

        Vo.HomeStatus homeStatus = h == null ? new Vo.HomeStatus(0, "ALL_CLEAR", null)
                : new Vo.HomeStatus(h.level(), h.reason(), TimeUtil.toCn(h.since()));

        Vo.ActiveAlert activeVo = active == null ? null
                : new Vo.ActiveAlert(active.id(), active.type(), active.level(), active.state(),
                        TimeUtil.toCn(active.triggeredAt()));

        return new Vo.Shadow(deviceId, s.online(),
                s.updatedAt() == null ? TimeUtil.nowCn() : TimeUtil.toCn(s.updatedAt()),
                homeStatus, sensors, activeVo);
    }

    /**
     * 下行命令（§9）：<b>固定 501</b>，不是 404。
     *
     * <p>为什么要保留一个"永远失败"的接口：固件里 {@code light_control} /
     * {@code motor_control} / {@code auto_control} 都已删除，服务端根本没有可下发的命令。
     * 返回 404 会让客户端以为"路径写错了"，返回 501 才说明
     * 「接口存在、能力没有」—— 前端据此隐藏入口，也符合设计文档 §0.2 的错误码表。
     *
     * <p>先做成员校验再抛 501：不能让非成员通过这个接口探测设备是否存在。
     */
    public void command(long userId, String deviceId, Object body) {
        access.requireMember(userId, deviceId);
        throw ApiException.notImplemented("COMMAND_NOT_SUPPORTED",
                "这台设备当前没有可执行的下行命令（固件已移除灯光 / 电机 / 自动控制）");
    }

    /** 供模拟上报与后续 AMQP 接入调用 */
    public void touchOnline(String deviceId, boolean online) {
        deviceRepo.touchOnline(deviceId, online);
    }

    /** 写一条「看过」审计；写失败只记日志，绝不影响业务接口 */
    private void auditView(long userId, String role, String deviceId, String api) {
        String key = userId + "|" + api + "|" + deviceId;
        long now = System.currentTimeMillis();
        Long last = lastAudit.get(key);
        if (last != null && now - last < AUDIT_INTERVAL_MS) {
            return;
        }
        lastAudit.put(key, now);
        try {
            userRepo.audit(userId, role, "GET", api, deviceId, "ALLOW", null);
        } catch (Exception ignored) {
            // 审计是旁路：不能因为审计失败让 App 读不到数据
        }
    }
}
