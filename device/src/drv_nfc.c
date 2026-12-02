/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * NFC 配网标签：把设备当前 IP 写进板载 NT3H1x，
 * 手机碰一下就能打开配置页（系统识别成网址，不需要装 App）。
 */

#include <stdio.h>
#include <string.h>

#include "lz_hardware.h"
#include "lz_hardware/errno.h"   /* LZ_HARDWARE_SUCCESS */
#include "nfc.h"
#include "drv_nfc.h"

/* 上次写入的 IP 缓存。用厂商区自定义 ID（VENDOR_ID_CUSTOM 起始，每个 ID 64 字节），
 * 不动 SDK 自己的 ssid/password 那几个 ID。 */
#define NFC_LAST_IP_ID      ((VendorID)(VENDOR_ID_CUSTOM + 1))
#define NFC_LAST_IP_LEN     16

/***************************************************************
 * 函数名称: drv_nfc_init
 * 说    明: 初始化板载 NT3H1x 标签
 *           内部会改 GRF 把 GPIO0_PD1/PD2 复用成 I2C2_M0，
 *           与传感器的 I2C0_M2、蜂鸣器/风扇的 M0 组 PWM 都不冲突。
 * 参    数: 无
 * 返 回 值: 0 成功，非 0 失败
 ***************************************************************/
int drv_nfc_init(void)
{
    unsigned int ret = nfc_init();

    if (ret != 0)
    {
        printf("nfc: init failed (%u)\n", ret);
        return -1;
    }

    return 0;
}

/***************************************************************
 * 函数名称: drv_nfc_write_url
 * 说    明: 把 "http://<ip>" 写进标签（payload 只放 IP，前缀码 0x03 会补 http://）
 *           写 EEPROM 每页有 3s 等待，所以只在 IP 变化时写。
 * 参    数: ip：点分十进制字符串
 * 返 回 值: 0 成功（含无需重写）；-1 参数错；-2 初始化失败；-3 写入失败
 ***************************************************************/
int drv_nfc_write_url(const char *ip)
{
    unsigned char last[NFC_LAST_IP_LEN] = {0};
    unsigned char save[NFC_LAST_IP_LEN] = {0};
    char payload[NFC_LAST_IP_LEN] = {0};

    if (ip == NULL || ip[0] == 0)
    {
        return -1;
    }

    /* IP 没变就不用再写一遍，省 EEPROM 寿命、也省开机那几秒 */
    if (VendorGet(NFC_LAST_IP_ID, last, sizeof(last)) == LZ_HARDWARE_SUCCESS &&
        strncmp((const char *)last, ip, NFC_LAST_IP_LEN) == 0)
    {
        printf("nfc: url unchanged (%s), skip write\n", ip);
        return 0;
    }

    if (drv_nfc_init() != 0)
    {
        return -2;
    }

    strncpy(payload, ip, sizeof(payload) - 1);

    /* NDEFFirstPos：覆盖整条记录。用 LastPos 会往后追加，多开关几次标签就塞满 */
    if (nfc_store_uri_http(NDEFFirstPos, (uint8_t *)payload) != true)
    {
        printf("nfc: write url failed\n");
        return -3;
    }

    strncpy((char *)save, ip, sizeof(save) - 1);
    VendorSet(NFC_LAST_IP_ID, save, sizeof(save));

    printf("nfc: url written -> http://%s\n", ip);
    return 0;
}

/***************************************************************
 * 函数名称: drv_nfc_get_last_url
 * 说    明: 读回上次写进标签的 IP
 * 参    数: buf/buf_len 输出缓冲
 * 返 回 值: 1 有记录，0 没有
 ***************************************************************/
int drv_nfc_get_last_url(char *buf, int buf_len)
{
    unsigned char last[NFC_LAST_IP_LEN] = {0};

    if (buf == NULL || buf_len <= 0)
    {
        return 0;
    }

    if (VendorGet(NFC_LAST_IP_ID, last, sizeof(last)) != LZ_HARDWARE_SUCCESS || last[0] == 0)
    {
        buf[0] = 0;
        return 0;
    }

    last[NFC_LAST_IP_LEN - 1] = 0;
    strncpy(buf, (const char *)last, buf_len - 1);
    buf[buf_len - 1] = 0;

    return 1;
}
