package com.anjuhe.server.controller;

import java.util.Map;

import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.anjuhe.server.common.AuthContext;
import com.anjuhe.server.dto.Dto;
import com.anjuhe.server.service.AuthService;
import com.anjuhe.server.vo.Vo;

import jakarta.validation.Valid;

/** 认证与账号：手机号 + 验证码，无密码（§8.11） */
@RestController
@RequestMapping("/api")
public class AuthController {

    private final AuthService authService;

    public AuthController(AuthService authService) {
        this.authService = authService;
    }

    @PostMapping("/auth/send-code")
    public Map<String, Object> sendCode(@Valid @RequestBody Dto.SendCodeReq req) {
        int expiresIn = authService.sendCode(req.phone());
        return Map.of("expiresIn", expiresIn);
    }

    @PostMapping("/auth/verify")
    public Vo.Login verify(@Valid @RequestBody Dto.VerifyReq req) {
        return authService.verify(req);
    }

    @PostMapping("/auth/register")
    public ResponseEntity<Vo.Login> register(@Valid @RequestBody Dto.RegisterReq req) {
        return ResponseEntity.status(201).body(authService.register(req));
    }

    @GetMapping("/users/me")
    public Vo.Me me() {
        return authService.me(AuthContext.userId());
    }

    /** 无状态 JWT：服务端不保存会话，前端丢弃 token 即可 */
    @PostMapping("/auth/logout")
    public ResponseEntity<Void> logout() {
        return ResponseEntity.noContent().build();
    }
}
