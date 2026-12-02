package com.anjuhe.server.config;

import org.springframework.context.annotation.Configuration;
import org.springframework.web.servlet.config.annotation.CorsRegistry;
import org.springframework.web.servlet.config.annotation.InterceptorRegistry;
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer;

import com.anjuhe.server.common.AuthInterceptor;

@Configuration
public class WebConfig implements WebMvcConfigurer {

    private final AuthInterceptor authInterceptor;

    public WebConfig(AuthInterceptor authInterceptor) {
        this.authInterceptor = authInterceptor;
    }

    @Override
    public void addInterceptors(InterceptorRegistry registry) {
        registry.addInterceptor(authInterceptor)
                .addPathPatterns("/api/**")
                // 登录注册与健康检查不需要 token；WS 握手单独校验（见 WsEndpoint）
                // /api/ext/** 是设备端上报入口：外部传感器没有账号，只带 X-Sensor-Token，
                // 由 ExtSensorService 自己校验令牌 —— 它进不了登录拦截器，否则一律 401。
                .excludePathPatterns("/api/auth/**", "/api/health", "/api/ext/**");
    }

    /** 演示环境：手机与电脑不同网段访问，放开跨域 */
    @Override
    public void addCorsMappings(CorsRegistry registry) {
        registry.addMapping("/**")
                .allowedOriginPatterns("*")
                .allowedMethods("GET", "POST", "PUT", "DELETE", "OPTIONS")
                .allowedHeaders("*")
                .maxAge(3600);
    }
}
