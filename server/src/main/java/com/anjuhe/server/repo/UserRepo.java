package com.anjuhe.server.repo;

import java.sql.PreparedStatement;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.support.GeneratedKeyHolder;
import org.springframework.jdbc.support.KeyHolder;
import org.springframework.stereotype.Repository;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.TimeUtil;

/**
 * 账号、验证码、设备绑定、审计、推送 token。
 * 直写 SQL：绑定关系的查询都是「按人查设备 + 带角色」，比套 ORM 更清楚。
 */
@Repository
public class UserRepo {

    private final JdbcTemplate jdbc;
    private final NamedParameterJdbcTemplate named;

    public UserRepo(JdbcTemplate jdbc, NamedParameterJdbcTemplate named) {
        this.jdbc = jdbc;
        this.named = named;
    }

    public record UserRow(long id, String phone, String nickname, String status) {
    }

    public record BindingRow(String deviceId, String displayName, String role, boolean owner, String state) {
    }

    /** 邀请/成员管理使用的完整关系；带用户昵称便于 owner 核对成员 */
    public record BindingMemberRow(long id, long userId, String deviceId, String displayName,
                                   String nickname, String phone, String role, boolean owner,
                                   String state, LocalDateTime unboundAt) {
    }

    // ---------------- 账号 ----------------

    public UserRow findByPhone(String phone) {
        List<UserRow> rows = jdbc.query(
                "SELECT id, phone, nickname, status FROM app_user WHERE phone = ?",
                (rs, i) -> new UserRow(rs.getLong("id"), rs.getString("phone"),
                        rs.getString("nickname"), rs.getString("status")),
                phone);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public UserRow findById(long id) {
        List<UserRow> rows = jdbc.query(
                "SELECT id, phone, nickname, status FROM app_user WHERE id = ?",
                (rs, i) -> new UserRow(rs.getLong("id"), rs.getString("phone"),
                        rs.getString("nickname"), rs.getString("status")),
                id);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public long insertUser(String phone, String nickname) {
        KeyHolder keyHolder = new GeneratedKeyHolder();
        jdbc.update(conn -> {
            PreparedStatement ps = conn.prepareStatement(
                    "INSERT INTO app_user (phone, nickname) VALUES (?, ?)",
                    PreparedStatement.RETURN_GENERATED_KEYS);
            ps.setString(1, phone);
            ps.setString(2, nickname);
            return ps;
        }, keyHolder);
        Number key = keyHolder.getKey();
        return key == null ? 0L : key.longValue();
    }

    public void touchLogin(long userId) {
        // 库里是 UTC（connectionTimeZone=UTC）：本地墙钟 +08:00 直接写会偏 8 小时
        jdbc.update("UPDATE app_user SET last_login_at = NOW(3) WHERE id = ?", userId);
    }

    // ---------------- 验证码 ----------------

    /**
     * 最近一条未使用且在有效期内的验证码。
     *
     * ⚠️ 比较基准必须是 {@link TimeUtil#nowUtc()}，**不能用 LocalDateTime.now()**：
     * 连接串是 connectionTimeZone=UTC，saveCode 写入的 expire_at 是 UTC 墙钟，
     * 而 LocalDateTime.now() 是 +08:00 墙钟，直接比会让「刚发的码」被判定为已过期
     * （表现为：发码成功、验证立刻报 CODE_EXPIRED，登录整个走不通）。
     */
    public String latestValidCode(String phone) {
        List<String> rows = jdbc.query(
                "SELECT code FROM sms_code WHERE phone = ? AND used = 0 AND expire_at > ? "
                        + "ORDER BY id DESC LIMIT 1",
                (rs, i) -> rs.getString("code"), phone, TimeUtil.nowUtc());
        return rows.isEmpty() ? null : rows.get(0);
    }

    public LocalDateTime latestCodeCreatedAt(String phone) {
        List<LocalDateTime> rows = jdbc.query(
                "SELECT created_at FROM sms_code WHERE phone = ? ORDER BY id DESC LIMIT 1",
                (rs, i) -> rs.getObject("created_at", LocalDateTime.class), phone);
        return rows.isEmpty() ? null : rows.get(0);
    }

    public int countCodesSince(String phone, LocalDateTime since) {
        Integer n = jdbc.queryForObject(
                "SELECT COUNT(*) FROM sms_code WHERE phone = ? AND created_at >= ?",
                Integer.class, phone, since);
        return n == null ? 0 : n;
    }

    /**
     * 发码落库。
     *
     * ⚠️ `created_at` 必须显式写，**不能依赖列默认值 CURRENT_TIMESTAMP(3)**：
     * 默认值取的是 MySQL 会话时区，若会话不是 UTC（例如用命令行 `mysql` 手工插数据，
     * 会话是 SYSTEM=+08:00），就会写进一个「比真实 UTC 晚 8 小时」的时间。
     * 而 {@link #latestCodeCreatedAt} 会把它当 UTC 和 nowUtc() 比，
     * 结果是「最后一次发码在未来」→ 发码接口永远 RATE_LIMITED，登录彻底走不通。
     * （2026-11-02 就是这么被卡住的：库里留了一行 created_at 比 UTC 晚 5 小时。）
     */
    public void saveCode(String phone, String code, LocalDateTime expireAt) {
        jdbc.update("INSERT INTO sms_code (phone, code, expire_at, created_at) VALUES (?, ?, ?, ?)",
                phone, code, expireAt, TimeUtil.nowUtc());
    }

    public void useCode(String phone) {
        jdbc.update("UPDATE sms_code SET used = 1 WHERE phone = ? AND used = 0", phone);
    }

    // ---------------- 绑定 ----------------

    /** 当前生效的绑定（unbound_at 为空且已接受） */
    public BindingRow binding(long userId, String deviceId) {
        List<BindingRow> rows = named.query(
                "SELECT b.device_id, d.display_name, b.role, b.is_owner, b.state "
                        + "FROM user_device_binding b JOIN device d ON d.device_id = b.device_id "
                        + "WHERE b.user_id = :uid AND b.device_id = :did AND b.unbound_at IS NULL "
                        + "AND b.state = 'ACTIVE' "
                        + "ORDER BY FIELD(b.role,'ELDER','GUARDIAN','GRID','PROPERTY') LIMIT 1",
                Map.of("uid", userId, "did", deviceId),
                (rs, i) -> new BindingRow(rs.getString("device_id"), rs.getString("display_name"),
                        rs.getString("role"), rs.getBoolean("is_owner"), rs.getString("state")));
        return rows.isEmpty() ? null : rows.get(0);
    }

    public List<BindingRow> bindingsOf(long userId) {
        return named.query(
                "SELECT b.device_id, d.display_name, b.role, b.is_owner, b.state "
                        + "FROM user_device_binding b JOIN device d ON d.device_id = b.device_id "
                        + "WHERE b.user_id = :uid AND b.unbound_at IS NULL AND b.state = 'ACTIVE' "
                        + "ORDER BY b.id",
                Map.of("uid", userId),
                (rs, i) -> new BindingRow(rs.getString("device_id"), rs.getString("display_name"),
                        rs.getString("role"), rs.getBoolean("is_owner"), rs.getString("state")));
    }

    /** 推送目标：userId + 该用户在这台设备上的角色（WS 按角色过滤告警类型） */
    public record PushTarget(long userId, String role) {
    }

    /**
     * 该设备所有生效绑定者及其角色 —— 推送只发给他们，不广播。
     *
     * <p>必须带 role：同一台设备上可能有监护人 / 网格员 / 物业三种人，
     * 跌倒告警不能推给只看消防类的物业（见 {@code AccessService.visibleAlertTypes}）。
     */
    public List<PushTarget> pushTargets(String deviceId) {
        return named.query(
                "SELECT user_id, role FROM user_device_binding "
                        + "WHERE device_id = :did AND unbound_at IS NULL AND state = 'ACTIVE'",
                Map.of("did", deviceId),
                (rs, i) -> new PushTarget(rs.getLong("user_id"), rs.getString("role")));
    }

    /** 该设备所有生效绑定者的 userId —— 与 {@link #pushTargets} 同一口径，不重复写 SQL */
    public List<Long> userIdsOfDevice(String deviceId) {
        return pushTargets(deviceId).stream().map(PushTarget::userId).toList();
    }

    public boolean bindingExists(long userId, String deviceId, String role) {
        Integer n = named.queryForObject(
                "SELECT COUNT(*) FROM user_device_binding "
                        + "WHERE user_id = :uid AND device_id = :did AND role = :role AND unbound_at IS NULL",
                Map.of("uid", userId, "did", deviceId, "role", role), Integer.class);
        return n != null && n > 0;
    }

    public void insertBinding(long userId, String deviceId, String role, boolean owner, String state) {
        named.update("INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state) "
                        + "VALUES (:uid, :did, :role, :owner, :state)",
                Map.of("uid", userId, "did", deviceId, "role", role, "owner", owner, "state", state));
    }

    public int unbind(long userId, String deviceId) {
        return named.update("UPDATE user_device_binding SET unbound_at = ? "
                        + "WHERE user_id = :uid AND device_id = :did AND unbound_at IS NULL",
                Map.of("uid", userId, "did", deviceId));
    }

    // ---------------- 邀请 / 成员管理 ----------------

    private static final String MEMBER_SQL =
            "SELECT b.id, b.user_id, b.device_id, d.display_name, u.nickname, u.phone, "
                    + "       b.role, b.is_owner, b.state, b.unbound_at "
                    + "FROM user_device_binding b JOIN device d ON d.device_id = b.device_id "
                    + "JOIN app_user u ON u.id = b.user_id ";

    private static BindingMemberRow toMember(java.sql.ResultSet rs) throws java.sql.SQLException {
        return new BindingMemberRow(rs.getLong("id"), rs.getLong("user_id"), rs.getString("device_id"),
                rs.getString("display_name"), rs.getString("nickname"), rs.getString("phone"),
                rs.getString("role"), rs.getBoolean("is_owner"), rs.getString("state"),
                rs.getObject("unbound_at", LocalDateTime.class));
    }

    /** 按主键取关系（接受邀请、解绑都要带上 id 校验归属） */
    public BindingMemberRow bindingById(long id) {
        List<BindingMemberRow> rows = jdbc.query(MEMBER_SQL + "WHERE b.id = ?",
                (rs, i) -> toMember(rs), id);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 同一用户在同一设备上的当前关系（含 PENDING / 已解绑）；邀请去重用 */
    public BindingMemberRow anyBinding(long userId, String deviceId) {
        List<BindingMemberRow> rows = named.query(
                MEMBER_SQL + "WHERE b.user_id = :uid AND b.device_id = :did "
                        + "ORDER BY b.id DESC LIMIT 1",
                Map.of("uid", userId, "did", deviceId),
                (rs, i) -> toMember(rs));
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** 我收到的待接受邀请 */
    public List<BindingMemberRow> pendingOf(long userId) {
        return named.query(
                MEMBER_SQL + "WHERE b.user_id = :uid AND b.state = 'PENDING_ACCEPT' "
                        + "AND b.unbound_at IS NULL ORDER BY b.id DESC",
                Map.of("uid", userId),
                (rs, i) -> toMember(rs));
    }

    /** 设备成员（owner 管理用） */
    public List<BindingMemberRow> membersOf(String deviceId) {
        return named.query(
                MEMBER_SQL + "WHERE b.device_id = :did AND b.unbound_at IS NULL ORDER BY b.id",
                Map.of("did", deviceId),
                (rs, i) -> toMember(rs));
    }

    public long insertBindingGetId(long userId, String deviceId, String role, boolean owner, String state) {
        KeyHolder keyHolder = new GeneratedKeyHolder();
        named.update("INSERT INTO user_device_binding (user_id, device_id, role, is_owner, state) "
                        + "VALUES (:uid, :did, :role, :owner, :state)",
                new org.springframework.jdbc.core.namedparam.MapSqlParameterSource()
                        .addValue("uid", userId)
                        .addValue("did", deviceId)
                        .addValue("role", role)
                        .addValue("owner", owner)
                        .addValue("state", state),
                keyHolder);
        Number key = keyHolder.getKey();
        return key == null ? 0L : key.longValue();
    }

    /** 再次邀请：复用历史解绑行，避免撞唯一键 */
    public int reInvite(long id, String role) {
        return jdbc.update("UPDATE user_device_binding SET state = 'PENDING_ACCEPT', "
                + "role = ?, unbound_at = NULL, is_owner = 0 WHERE id = ?", role, id);
    }

    /** 接受邀请：只有本人在 PENDING_ACCEPT 时能改成 ACTIVE */
    public int acceptBinding(long id, long userId) {
        return jdbc.update("UPDATE user_device_binding SET state = 'ACTIVE', unbound_at = NULL "
                + "WHERE id = ? AND user_id = ? AND state = 'PENDING_ACCEPT' AND unbound_at IS NULL",
                id, userId);
    }

    /** 逻辑解绑：写 unbound_at，行保留（§8.12 删设备 ≠ 删数据） */
    public int unbindById(long id) {
        return named.update("UPDATE user_device_binding SET unbound_at = :now, state = 'UNBOUND' "
                        + "WHERE id = :id AND unbound_at IS NULL",
                Map.of("now", TimeUtil.nowUtc(), "id", id));
    }

    // ---------------- 审计 ----------------

    /**
     * 审计必须独立事务提交。
     *
     * <p>ACK / CLEAR 这些入口带 {@code @Transactional}，拒绝时抛异常会回滚整个事务；
     * 若审计跟着回滚，「越权尝试留痕」就永远不会落库（只留下自增 id 的空洞）。
     * 这里用 REQUIRES_NEW：外层回滚不影响审计行。
     */
    @Transactional(propagation = Propagation.REQUIRES_NEW)
    public void audit(Long actorUserId, String role, String method, String api,
                      String targetDevice, String result, String ip) {
        named.update("INSERT INTO authz_audit (actor_user_id, role, method, api, target_device, result, ip) "
                        + "VALUES (:actor, :role, :method, :api, :dev, :result, :ip)",
                Map.of("actor", actorUserId == null ? 0L : actorUserId,
                        "role", role == null ? "" : role,
                        "method", method == null ? "" : method,
                        "api", api == null ? "" : api,
                        "dev", targetDevice == null ? "" : targetDevice,
                        "result", result,
                        "ip", ip == null ? "" : ip));
    }
}
