/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 */

#ifndef _DRV_NFC_H_
#define _DRV_NFC_H_

/***************************************************************
 * 函数名称: drv_nfc_init
 * 说    明: 初始化板载 NT3H1x 标签（I2C2_M0 / 从地址 0x55）
 * 参    数: 无
 * 返 回 值: 0 成功，非 0 失败（芯片没接好/没供电）
 ***************************************************************/
int drv_nfc_init(void);

/***************************************************************
 * 函数名称: drv_nfc_write_url
 * 说    明: 把 "http://<ip>" 写进 NFC 标签，手机碰一下就打开这个地址。
 *           NDEF 里用 http 前缀（0x03），所以 payload 只放 IP，别带 "http://"。
 *           上次写入的 IP 存在 flash 里比对，IP 没变就不重复写 EEPROM。
 * 参    数: ip：点分十进制字符串，如 "192.168.2.35"
 * 返 回 值: 0 成功（含"无需重写"）；-1 参数错；-2 初始化失败；-3 写入失败
 ***************************************************************/
int drv_nfc_write_url(const char *ip);

/***************************************************************
 * 函数名称: drv_nfc_get_last_url
 * 说    明: 读回上次写进标签的 IP，便于串口排查
 * 参    数: buf/buf_len 输出缓冲
 * 返 回 值: 1 有记录，0 没有
 ***************************************************************/
int drv_nfc_get_last_url(char *buf, int buf_len);

#endif /* _DRV_NFC_H_ */
