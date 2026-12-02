/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 */

#ifndef _WIFI_CFG_H_
#define _WIFI_CFG_H_

/* 与 config_network.h 里 VENDOR_ID_WIFI_ROUTE_SSID / PASSWD 的存储长度保持一致
 * （iot_smart_home_example.c 里 char ssid[32] 正是按 32 字节写入的） */
#define WIFI_CFG_MAX_LEN    32

/***************************************************************
 * 函数名称: wifi_cfg_load
 * 说    明: 从 flash 读取网页配网保存过的账号密码
 * 参    数: ssid/ssid_len、pwd/pwd_len：输出缓冲区及其大小
 * 返 回 值: 1 读到有效配置；0 没有保存过（调用方应回落到编译期默认值）
 ***************************************************************/
int wifi_cfg_load(char *ssid, int ssid_len, char *pwd, int pwd_len);

/***************************************************************
 * 函数名称: wifi_cfg_save
 * 说    明: 把网页提交的账号密码写入 flash（VendorSet）
 * 参    数: ssid、pwd：以 '\0' 结尾的字符串
 * 返 回 值: 0 成功，负数失败
 ***************************************************************/
int wifi_cfg_save(const char *ssid, const char *pwd);

/***************************************************************
 * 函数名称: wifi_cfg_clear
 * 说    明: 清除保存的账号密码，下次开机回落到编译期默认值
 * 参    数: 无
 * 返 回 值: 无
 ***************************************************************/
void wifi_cfg_clear(void);

/***************************************************************
 * 函数名称: wifi_cfg_need_reboot
 * 说    明: 本次运行期间是否保存过新配置。
 *           WiFi 连接参数只在 SetWifiModeOn() 里一次性下发，
 *           运行中改 flash 不会重连，所以保存后必须重启才生效。
 * 参    数: 无
 * 返 回 值: 1 需要重启，0 不需要
 ***************************************************************/
int wifi_cfg_need_reboot(void);

#endif /* _WIFI_CFG_H_ */
