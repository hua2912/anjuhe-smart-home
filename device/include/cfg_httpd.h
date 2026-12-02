/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 */

#ifndef _CFG_HTTPD_H_
#define _CFG_HTTPD_H_

/* 配网验证期间（handle_save 在实测新 WiFi 连通性）置 1，
 * 通知 iot_thread 暂时不要抢 WiFi 重连，避免两个线程交替 SetWifiModeOn 导致验证结果不可靠。
 * 定义在 cfg_httpd.c，由 iot_smart_home_example.c(extern) 读取。 */
extern int g_cfg_testing;

/* 握手标志：1 = MQTT 线程已经停在安全睡眠点、不再碰 socket。
 * cfg_httpd 的执行线程必须先看到它为 1 才允许 SetWifiModeOff ——
 * 否则会在 MQTTYield 收发数据时拆掉 netif，socket 变野指针导致 HardFault。
 * 定义在 iot_smart_home_example.c，由本模块（cfg_apply_thread）读取。 */
extern volatile int g_mqtt_parked;

/* 上次配网保存的结果：0 无 / 1 成功 / 2 失败。失败时在配置页顶部显示回退横幅。
 * 定义在 cfg_httpd.c。 */
extern int g_cfg_last_result;

/***************************************************************
 * 函数名称: cfg_httpd_start
 * 说    明: 起一个极简 HTTP 服务在 80 端口，手机碰 NFC 打开设备 IP
 *           即可看到配置页，改完 WiFi 账号密码后保存并重启。
 *           页面里的"当前连接"就是传入的 ssid。
 * 参    数: ssid：当前生效的 WiFi 名称（可为 NULL）
 *           current_pwd：当前生效的密码，用户留空不改密码时沿用它
 * 返 回 值: 0 成功，负数失败
 ***************************************************************/
int cfg_httpd_start(const char *ssid, const char *current_pwd);

#endif /* _CFG_HTTPD_H_ */
