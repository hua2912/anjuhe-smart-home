/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 */

#ifndef _IOT_IDENTITY_H_
#define _IOT_IDENTITY_H_

/* ------------------------------------------------------------------
 * 设备云身份（多家庭分发用）
 *
 * 背景：华为云 IoTDA 里一个 family = 一台设备。如果所有板子都烧同一份
 * 固件、都用同一个 device_id，云端就只有一台设备，各家数据会混在一起。
 * 所以身份必须能按台改。
 *
 * 三级取值优先级：
 *   ① flash 里配过的（网页配网填的）
 *   ② 下面的出厂默认值
 *   ③ 都没有 → 用 ②
 *
 * ⚠️ 默认值必须保留：这块板开箱即用，不用为了"能上云"专门跑一次配网。
 *    只有分发给别的家庭时，才在配网页里填他们自己的 device_id / secret。
 * ------------------------------------------------------------------ */

/* 出厂默认身份：flash 没配过时用这两串，保证烧完就能连上云 */
#define IOT_DEFAULT_DEVICE_ID     "demo_device_01"
#define IOT_DEFAULT_DEVICE_SECRET "YourDeviceSecret"

/* clientId 里的时间戳。华为云格式：{device_id}_0_0_{yyyyMMddHH}
 * 中间的 _0_0_ 是"明文密钥"模式，平台【不校验】这个时间戳，
 * 所以这里写死一个固定值即可，不必依赖 NTP 校时。
 * 现场证据：固件里一直写 2026101512，两周后仍能正常连接。 */
#define IOT_CLIENT_ID_TS          "2025010100"

/* device_id 最大长度（含结尾 '\0'）。VendorGet/VendorSet 的 len 必须 < 64，
 * 这里取 63，给 SDK 内部留一格余量。 */
#define IOT_DEVID_MAX             63

/***************************************************************
 * 函数名称: iot_identity_init
 * 说    明: 从 flash 加载设备身份；没配过则保留出厂默认值。
 *           可重复调用，内部只真正执行一次。
 ***************************************************************/
void iot_identity_init(void);

/* 取当前生效的 device_id / secret（均为 '\0' 结尾的字符串）。
 * secret 是"控制台里该设备密钥的原样字符串"：可能是平台自动生成的
 * 64 位十六进制，也可能是注册时自定义的 8~32 位短密钥。 */
const char *iot_identity_devid(void);
const char *iot_identity_secret(void);

/* 当前身份是否被配网改过（1 = 改过，0 = 还在用出厂默认） */
int iot_identity_is_customized(void);

/***************************************************************
 * 函数名称: iot_identity_check
 * 说    明: 只校验格式、不写 flash。配网页在提交时先调一次，
 *           格式不对立刻报错，不用等 15 秒 WiFi 验证跑完才发现。
 * 参    数: devid / secret；NULL 或空串表示"这项不修改"，直接通过
 * 返 回 值: 0 合法（或无需修改），-1 格式不对
 ***************************************************************/
int iot_identity_check(const char *devid, const char *secret);

/***************************************************************
 * 函数名称: iot_identity_save
 * 说    明: 保存设备身份到 flash
 * 参    数: devid   设备 ID；传 NULL 或空串表示"不修改"
 *           secret  设备密钥（8~64 位可打印 ASCII，与控制台该设备的密钥一致）；传 NULL 或空串表示"不修改"
 * 返 回 值: 0 成功（或无需修改），-1 参数非法或写 flash 失败
 * 说    明: 只在 WiFi 连通性验证通过后调用，避免留下半套配置。
 ***************************************************************/
int iot_identity_save(const char *devid, const char *secret);

/***************************************************************
 * 函数名称: iot_identity_client_id
 * 说    明: 拼出 MQTT 的 clientId：{device_id}_0_0_{ts}
 * 参    数: out/out_len 输出缓冲区（建议 >= 96 字节）
 ***************************************************************/
void iot_identity_client_id(char *out, int out_len);

#endif // _IOT_IDENTITY_H_
