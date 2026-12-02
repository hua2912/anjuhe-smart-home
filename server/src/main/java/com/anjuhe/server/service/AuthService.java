package com.anjuhe.server.service;

import java.time.LocalDateTime;
import java.util.List;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import com.anjuhe.server.common.ApiException;
import com.anjuhe.server.common.JwtService;
import com.anjuhe.server.common.TimeUtil;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.repo.UserRepo;
import com.anjuhe.server.vo.Vo;

/** 认证与账号（§8.11：手机号 + 验证码，无密码；账号只是钥匙，不是权限） */
@Service
public class AuthService {

    private final UserRepo userRepo;
    private final JwtService jwt;
    private final String demoCode;

    public AuthService(UserRepo userRepo, JwtService jwt,
                       @Value("${app.demo.sms-code:123456}") String demoCode) {
        this.userRepo = userRepo;
        this.jwt = jwt;
        this.demoCode = demoCode;
    }

    /** 发验证码：同号 60s 一条、每小时最多 10 条 */
    public int sendCode(String phone) {
        // 库里的 created_at 是 UTC（连接串 connectionTimeZone=UTC），比较必须用 nowUtc
        LocalDateTime last = userRepo.latestCodeCreatedAt(phone);
        if (last != null && last.isAfter(TimeUtil.nowUtc().minusSeconds(60))) {
            throw ApiException.tooMany("RATE_LIMITED", "验证码发送太频繁，请 60 秒后再试");
        }
        if (userRepo.countCodesSince(phone, TimeUtil.nowUtc().minusHours(1)) >= 10) {
            throw ApiException.tooMany("RATE_LIMITED", "该手机号 1 小时内发送次数过多，请稍后再试");
        }
        userRepo.saveCode(phone, demoCode, TimeUtil.nowUtc().plusMinutes(5));
        // 演示环境不真发短信，验证码固定并打印在日志里
        return 300;
    }

    @Transactional
    public Vo.Login verify(Dto.VerifyReq req) {
        checkCode(req.phone(), req.code());

        UserRepo.UserRow user = userRepo.findByPhone(req.phone());
        if (user == null) {
            // 新用户：验证码已校验通过，等前端补一个「您的称呼」，不再要求重发
            return new Vo.Login(null, 0, true, new Vo.User(0, null, req.phone()));
        }
        userRepo.useCode(req.phone());
        userRepo.touchLogin(user.id());
        return login(user);
    }

    @Transactional
    public Vo.Login register(Dto.RegisterReq req) {
        checkCode(req.phone(), req.code());

        UserRepo.UserRow user = userRepo.findByPhone(req.phone());
        if (user == null) {
            long id = userRepo.insertUser(req.phone(), req.nickname());
            userRepo.useCode(req.phone());
            userRepo.touchLogin(id);
            user = userRepo.findById(id);
        }
        if (user == null || "DISABLED".equals(user.status())) {
            throw ApiException.forbidden("ACCOUNT_DISABLED", "该账号已被停用");
        }
        return login(user);
    }

    public Vo.Me me(long userId) {
        UserRepo.UserRow user = userRepo.findById(userId);
        if (user == null) {
            throw ApiException.unauthorized("UNAUTHORIZED", "账号不存在，请重新登录");
        }
        List<Vo.DeviceBrief> devices = userRepo.bindingsOf(userId).stream()
                .map(b -> new Vo.DeviceBrief(b.deviceId(), b.displayName(), b.role()))
                .toList();
        return new Vo.Me(user.id(), user.nickname(), user.phone(), devices);
    }

    // ---------------- 内部 ----------------

    private void checkCode(String phone, String code) {
        String valid = userRepo.latestValidCode(phone);
        if (valid == null) {
            throw ApiException.unauthorized("CODE_EXPIRED", "验证码已过期，请重新获取");
        }
        if (!valid.equals(code)) {
            throw ApiException.unauthorized("CODE_INVALID", "验证码不正确");
        }
    }

    private Vo.Login login(UserRepo.UserRow user) {
        String token = jwt.issue(user.id());
        return new Vo.Login(token, jwt.getTtlSeconds(), false,
                new Vo.User(user.id(), user.nickname(), user.phone()));
    }

    /**
     * 手机号打码 —— **当前已不再使用**。
     *
     * <p>需求方要求界面一律显示完整号码（演示时要能直接拨号给老人/家属），
     * 所以 {@link #me}、{@link #login}、新用户 verify 都直接下发 {@code phone}。
     * 保留这个方法是给生产环境留个开关：真要按 FR-11.3 打码，把调用点换回来即可。
     */
    static String mask(String phone) {
        if (phone == null || phone.length() != 11) {
            return phone;
        }
        return phone.substring(0, 3) + "****" + phone.substring(7);
    }
}
