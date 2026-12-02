/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 */

#include <stdio.h>
#include <string.h>

#include "wifi_cfg.h"
#include "config_network.h"
#include "lz_hardware/errno.h"   /* LZ_HARDWARE_SUCCESS：lz_hardware.h 没带这个头 */

/* 本次运行是否保存过新配置（保存后必须重启才生效） */
static int s_need_reboot = 0;

/***************************************************************
 * 函数名称: wifi_cfg_load
 * 说    明: 从 flash 读取网页配网保存过的账号密码
 *           存储区就是 SDK 自己的 VENDOR_ID_WIFI_ROUTE_SSID / PASSWD，
 *           与 iot_thread 里 VendorSet 写的是同一块，天然一致。
 * 参    数: ssid/ssid_len、pwd/pwd_len：输出缓冲区及其大小
 * 返 回 值: 1 读到有效配置；0 没保存过（或读失败）
 ***************************************************************/
int wifi_cfg_load(char *ssid, int ssid_len, char *pwd, int pwd_len)
{
    unsigned char ssid_buf[WIFI_CFG_MAX_LEN] = {0};
    unsigned char pwd_buf[WIFI_CFG_MAX_LEN] = {0};
    int ok = 1;

    if (ssid == NULL || pwd == NULL || ssid_len <= 0 || pwd_len <= 0)
    {
        return 0;
    }

    if (VendorGet(VENDOR_ID_WIFI_ROUTE_SSID, ssid_buf, sizeof(ssid_buf)) != LZ_HARDWARE_SUCCESS)
    {
        ok = 0;
    }
    if (VendorGet(VENDOR_ID_WIFI_ROUTE_PASSWD, pwd_buf, sizeof(pwd_buf)) != LZ_HARDWARE_SUCCESS)
    {
        ok = 0;
    }

    /* 首字节为 0 视为未写入（有些方案读成功但内容是全零） */
    if (ssid_buf[0] == 0)
    {
        ok = 0;
    }

    if (!ok)
    {
        printf("wifi_cfg: no saved ssid, use default\n");
        return 0;
    }

    /* 强制 '\0' 结尾，防止 32 字节整段写满时把后面的栈数据当字符串读 */
    ssid_buf[WIFI_CFG_MAX_LEN - 1] = 0;
    pwd_buf[WIFI_CFG_MAX_LEN - 1] = 0;

    strncpy(ssid, (const char *)ssid_buf, ssid_len - 1);
    ssid[ssid_len - 1] = 0;

    strncpy(pwd, (const char *)pwd_buf, pwd_len - 1);
    pwd[pwd_len - 1] = 0;

    printf("wifi_cfg: loaded ssid=%s\n", ssid);
    return 1;
}

/***************************************************************
 * 函数名称: wifi_cfg_save
 * 说    明: 把网页提交的账号密码写入 flash
 *           写入长度固定 32 字节（与 iot_thread 里 sizeof(ssid) 一致），
 *           不足部分补 0，避免残留上一组配置的尾巴。
 * 参    数: ssid、pwd：以 '\0' 结尾的字符串
 * 返 回 值: 0 成功，-1 参数错，-2 写 ssid 失败，-3 写密码失败
 ***************************************************************/
int wifi_cfg_save(const char *ssid, const char *pwd)
{
    unsigned char ssid_buf[WIFI_CFG_MAX_LEN] = {0};
    unsigned char pwd_buf[WIFI_CFG_MAX_LEN] = {0};

    if (ssid == NULL || pwd == NULL || ssid[0] == 0)
    {
        return -1;
    }

    strncpy((char *)ssid_buf, ssid, sizeof(ssid_buf) - 1);
    strncpy((char *)pwd_buf, pwd, sizeof(pwd_buf) - 1);

    if (VendorSet(VENDOR_ID_WIFI_ROUTE_SSID, ssid_buf, sizeof(ssid_buf)) != LZ_HARDWARE_SUCCESS)
    {
        printf("wifi_cfg: write ssid failed\n");
        return -2;
    }

    if (VendorSet(VENDOR_ID_WIFI_ROUTE_PASSWD, pwd_buf, sizeof(pwd_buf)) != LZ_HARDWARE_SUCCESS)
    {
        printf("wifi_cfg: write password failed\n");
        return -3;
    }

    printf("wifi_cfg: saved ssid=%s\n", ssid);
    s_need_reboot = 1;
    return 0;
}

/***************************************************************
 * 函数名称: wifi_cfg_need_reboot
 * 说    明: 本次运行期间是否保存过新配置
 * 参    数: 无
 * 返 回 值: 1 需要重启，0 不需要
 ***************************************************************/
int wifi_cfg_need_reboot(void)
{
    return s_need_reboot;
}

/***************************************************************
 * 函数名称: wifi_cfg_clear
 * 说    明: 清除保存的账号密码
 * 参    数: 无
 * 返 回 值: 无
 ***************************************************************/
void wifi_cfg_clear(void)
{
    unsigned char zero[WIFI_CFG_MAX_LEN] = {0};

    VendorSet(VENDOR_ID_WIFI_ROUTE_SSID, zero, sizeof(zero));
    VendorSet(VENDOR_ID_WIFI_ROUTE_PASSWD, zero, sizeof(zero));
    printf("wifi_cfg: cleared\n");
}
