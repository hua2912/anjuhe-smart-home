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

#include "iot_identity.h"
#include "lz_hardware/vendor.h"
#include "lz_hardware/errno.h"

/* flash 里占四个自定义 ID（每个 ID 是 64 字节）：
 *   CUSTOM + 1 → 已被 drv_nfc.c 用来存"上次写进 NFC 的 IP"
 *   CUSTOM + 2 → device_id（字符串，最多 62 字符 + '\0'）
 *   CUSTOM + 3 → 密钥第 1 段（最多 63 字节）
 *   CUSTOM + 4 → 密钥第 2 段（剩余字节）
 *
 * 为什么密钥要拆两段：
 *   VendorSet 单条 len 必须 < 64，而华为云密钥最长 64 字符
 *   （平台自动生成的随机密钥就是 64 位十六进制），加 '\0' 共 65 字节，
 *   一条 ID 放不下 → 拆成 63 + 剩余，读取时拼回去。
 *
 * ⚠️ 早期版本假定"密钥必须是 64 位十六进制"（转 32 字节二进制存），
 *   但华为云允许**自定义密钥**（8~32 位，例如 Abc12345），
 *   那类密钥会被判非法、配网页直接 400 存不进去 —— 已改为按字符串存。 */
#define ID_DEVID          ((VendorID)(VENDOR_ID_CUSTOM + 2))
#define ID_SECRET_1       ((VendorID)(VENDOR_ID_CUSTOM + 3))
#define ID_SECRET_2       ((VendorID)(VENDOR_ID_CUSTOM + 4))
#define SECRET_SEG_LEN    63      /* 单段容量；两条合计 126，实际限用 64 */
#define SECRET_MIN_LEN    8       /* 华为云自定义密钥最短 8 位 */
#define SECRET_MAX_LEN    64      /* 平台自动生成的随机密钥最长 64 位十六进制 */
#define DEVID_MIN_LEN     8

/* 当前生效的身份（'\0' 结尾） */
static char s_devid[IOT_DEVID_MAX + 1]  = {0};
static char s_secret[SECRET_MAX_LEN + 1] = {0};
static int  s_customized = 0;
static int  s_loaded = 0;

/***************************************************************
 * 函数名称: is_all_zero
 * 说    明: 判断缓冲区是否全 0（VendorGet 读未写过的区域会返回全 0）
 ***************************************************************/
static int is_all_zero(const unsigned char *buf, int len)
{
    int i;

    for (i = 0; i < len; i++)
    {
        if (buf[i] != 0)
        {
            return 0;
        }
    }
    return 1;
}

/***************************************************************
 * 函数名称: is_valid_devid
 * 说    明: 校验 device_id 形态：只允许字母、数字、下划线、连字符、点，
 *           长度 8~62。挡掉 flash 里的历史垃圾数据和用户在网页上乱填的值。
 ***************************************************************/
static int is_valid_devid(const char *s)
{
    int i;
    int n;

    if (s == NULL)
    {
        return 0;
    }
    n = (int)strlen(s);
    if (n < DEVID_MIN_LEN || n > (IOT_DEVID_MAX - 1))
    {
        return 0;
    }

    for (i = 0; i < n; i++)
    {
        char c = s[i];
        int ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
                 (c >= 'A' && c <= 'Z') || c == '_' || c == '-' || c == '.';
        if (!ok)
        {
            return 0;
        }
    }

    return 1;
}

/***************************************************************
 * 函数名称: is_valid_secret
 * 说    明: 校验设备密钥。
 *
 *   ⚠️ 华为云的设备密钥**没有固定格式**，两种都合法：
 *     ① 平台自动生成的随机密钥：64 位十六进制
 *     ② 注册设备时自定义的密钥：8~32 位，字母数字（例如 Abc12345）
 *   早期版本按"必须正好 64 位十六进制"校验，把 ② 全判非法 ——
 *   用户换了自建密钥的设备后在配网页根本保存不了。已放宽。
 *
 *   只挡掉：长度越界、空格/控制字符/非 ASCII、以及会破坏表单编码的
 *   '&' '=' '%' 三个字符（表单是 application/x-www-form-urlencoded）。
 ***************************************************************/
static int is_valid_secret(const char *s)
{
    int i;
    int n;

    if (s == NULL)
    {
        return 0;
    }
    n = (int)strlen(s);
    if (n < SECRET_MIN_LEN || n > SECRET_MAX_LEN)
    {
        return 0;
    }

    for (i = 0; i < n; i++)
    {
        unsigned char c = (unsigned char)s[i];
        if (c <= 0x20 || c >= 0x7F)
        {
            return 0;   /* 空格、控制字符、中文 */
        }
        if (c == '&' || c == '=' || c == '%')
        {
            return 0;   /* 表单编码分隔符，填了也传不过来 */
        }
    }

    return 1;
}

/* ------------------------------------------------------------------ */

void iot_identity_init(void)
{
    unsigned char devid_buf[IOT_DEVID_MAX] = {0};
    unsigned char sec1[SECRET_SEG_LEN] = {0};
    unsigned char sec2[SECRET_SEG_LEN] = {0};
    int from_flash = 0;

    if (s_loaded)
    {
        return;
    }
    s_loaded = 1;

    /* 先从出厂默认值起步 —— 保证任何时候都有可用的身份 */
    strncpy(s_devid, IOT_DEFAULT_DEVICE_ID, sizeof(s_devid) - 1);
    s_devid[sizeof(s_devid) - 1] = 0;
    strncpy(s_secret, IOT_DEFAULT_DEVICE_SECRET, sizeof(s_secret) - 1);
    s_secret[sizeof(s_secret) - 1] = 0;

    /* device_id：flash 里有合法值才覆盖 */
    if (VendorGet(ID_DEVID, devid_buf, sizeof(devid_buf)) == LZ_HARDWARE_SUCCESS)
    {
        devid_buf[sizeof(devid_buf) - 1] = 0;
        if (devid_buf[0] != 0 && is_valid_devid((char *)devid_buf))
        {
            strncpy(s_devid, (char *)devid_buf, sizeof(s_devid) - 1);
            s_devid[sizeof(s_devid) - 1] = 0;
            from_flash = 1;
        }
    }

    /* secret：两段拼起来，第 1 段非全 0 才算配过 */
    if (VendorGet(ID_SECRET_1, sec1, sizeof(sec1)) == LZ_HARDWARE_SUCCESS)
    {
        if (!is_all_zero(sec1, sizeof(sec1)))
        {
            sec1[sizeof(sec1) - 1] = 0;
            strncpy(s_secret, (char *)sec1, sizeof(s_secret) - 1);
            s_secret[sizeof(s_secret) - 1] = 0;

            if (VendorGet(ID_SECRET_2, sec2, sizeof(sec2)) == LZ_HARDWARE_SUCCESS)
            {
                sec2[sizeof(sec2) - 1] = 0;
                /* 只可能出现在长度 > 63 的情况（64 位十六进制密钥） */
                strncat(s_secret, (char *)sec2,
                        sizeof(s_secret) - strlen(s_secret) - 1);
            }

            if (is_valid_secret(s_secret))
            {
                from_flash = 1;
            }
            else
            {
                /* flash 里是垃圾：退回出厂默认，别拿它去连（连不上还查不出原因） */
                strncpy(s_secret, IOT_DEFAULT_DEVICE_SECRET, sizeof(s_secret) - 1);
                s_secret[sizeof(s_secret) - 1] = 0;
                printf("iot_identity: bad secret in flash, fallback to default\n");
            }
        }
    }

    s_customized = from_flash;

    printf("iot_identity: devid=%s secret=%s (%d chars, %s)\n",
           s_devid,
           (s_secret[0] != 0) ? "****" : "EMPTY",
           (int)strlen(s_secret),
           s_customized ? "from flash" : "factory default");
}

const char *iot_identity_devid(void)
{
    iot_identity_init();
    return s_devid;
}

const char *iot_identity_secret(void)
{
    iot_identity_init();
    return s_secret;
}

int iot_identity_is_customized(void)
{
    iot_identity_init();
    return s_customized;
}

/* 配网提交前的格式预校验，不写 flash。
 * devid / secret 传 NULL 或空串表示"这一项不改"，跳过校验；
 * 非空才查格式（devid 长度与字符集、secret 8~64 位）。
 * 返回 0 通过、-1 不通过——调用方据此回 400，且绝不落盘。
 * 和 iot_identity_save 分开的原因：校验失败不能留下半套配置。 */
int iot_identity_check(const char *devid, const char *secret)
{
    if (devid != NULL && devid[0] != 0 && !is_valid_devid(devid))
    {
        return -1;
    }
    if (secret != NULL && secret[0] != 0 && !is_valid_secret(secret))
    {
        return -1;
    }
    return 0;
}

/* 把设备身份写进 flash 自定义区，返回 0 表示成功。
 * devid 与 secret 分开存；secret 还要拆成两段（CUSTOM+3 / CUSTOM+4），
 * 因为单个自定义区放不下 64 位的长密钥。
 * ⚠️ 只允许在"WiFi 已连通"之后调用：先改身份再验证网络，
 *    失败时会留下"身份变了、网没通"的半套状态，现场既上不了网也查不出哪步错。 */
int iot_identity_save(const char *devid, const char *secret)
{
    unsigned char devid_buf[IOT_DEVID_MAX] = {0};
    unsigned char sec1[SECRET_SEG_LEN] = {0};
    unsigned char sec2[SECRET_SEG_LEN] = {0};
    int changed = 0;

    iot_identity_init();

    /* ---- device_id ---- */
    if (devid != NULL && devid[0] != 0)
    {
        if (!is_valid_devid(devid))
        {
            printf("iot_identity: bad devid len=%d\n", (int)strlen(devid));
            return -1;
        }
        /* 长度含结尾 '\0'，必须 < 64 */
        strncpy((char *)devid_buf, devid, sizeof(devid_buf) - 1);
        if (VendorSet(ID_DEVID, devid_buf, sizeof(devid_buf)) != LZ_HARDWARE_SUCCESS)
        {
            printf("iot_identity: save devid failed\n");
            return -1;
        }
        strncpy(s_devid, devid, sizeof(s_devid) - 1);
        s_devid[sizeof(s_devid) - 1] = 0;
        changed = 1;
    }

    /* ---- secret（字符串，拆成两段存）---- */
    if (secret != NULL && secret[0] != 0)
    {
        int n1;

        if (!is_valid_secret(secret))
        {
            printf("iot_identity: bad secret len=%d\n", (int)strlen(secret));
            return -1;
        }

        n1 = (int)strlen(secret);
        if (n1 > SECRET_SEG_LEN - 1)
        {
            n1 = SECRET_SEG_LEN - 1;      /* 第 1 段最多 62 字符 */
        }

        memcpy(sec1, secret, n1);
        /* 剩余部分进第 2 段（64 位十六进制密钥时会用到 2 字节） */
        memcpy(sec2, secret + n1, strlen(secret) - n1);

        if (VendorSet(ID_SECRET_1, sec1, sizeof(sec1)) != LZ_HARDWARE_SUCCESS ||
            VendorSet(ID_SECRET_2, sec2, sizeof(sec2)) != LZ_HARDWARE_SUCCESS)
        {
            printf("iot_identity: save secret failed\n");
            return -1;
        }

        strncpy(s_secret, secret, sizeof(s_secret) - 1);
        s_secret[sizeof(s_secret) - 1] = 0;
        changed = 1;
    }

    if (changed)
    {
        s_customized = 1;
        printf("iot_identity: saved, devid=%s\n", s_devid);
    }

    return 0;
}

/* 拼 MQTT clientId：<device_id>_0_0_<IOT_CLIENT_ID_TS>。
 * 最后一段在华为云的约定里是"时间戳"，用来避免同一 device_id 的多个实例互相顶号；
 * 我们用的是编译期固定值，因此同一个 device_id 只允许存在一台设备——
 * 这正符合本项目的场景（一台板子一个身份），重复烧录同一身份会互踢。 */
void iot_identity_client_id(char *out, int out_len)
{
    if (out == NULL || out_len <= 0)
    {
        return;
    }

    iot_identity_init();
    snprintf(out, out_len, "%s_0_0_%s", s_devid, IOT_CLIENT_ID_TS);
    out[out_len - 1] = 0;
}
