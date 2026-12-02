/*
 * Copyright (c) 2024 iSoftStone Education Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#ifndef __SU_03T_H__
#define __SU_03T_H__


enum auto_command
{
    auto_state_on = 0x0001,
    auto_state_off,
};

enum light_command
{
    light_state_on = 0x0101,
    light_state_off,
};

enum motor_command
{
    motor_state_on = 0x0201,
    motor_state_off,
};

enum senror_command
{
    temperature_get = 0x0301,
    humidity_get,
    illumination_get,
};

/* 手动报警（求助）语音命令。
 * smartpi.cn 要填的值（十六进制 = 十进制）：
 *     「报警」    -> 0x0401 = 1025   只开不关（见下）
 *     「取消报警」-> 0x0402 = 1026   只关（可选项，不用就不配）
 *
 * ⚠️ 语音故意做成「只开不关」，与机身上的 K3 不一样：
 *    K3 是开关（按一下开、再按一下关），但老人求救时往往连喊好几声，
 *    语音要是也用开关语义，第二声就会【自己把求助关掉】。
 *    所以：语音只负责开（0x0401），解除交给 K3 或语音 0x0402。
 *    这样既不会自己关掉求助，K3 误触了也还能关掉。
 *
 * 效果与 K3 一致：红灯常亮 + 蜂鸣器持续鸣叫；不影响首页「环境正常/异常」
 * （那是传感器超阈值才切，手动求助是另一条告警）。 */
enum alarm_command
{
    alarm_on = 0x0401,
    alarm_off,
};


/* ------------------------------------------------------------------
 * 播报词条索引（板子 -> 模块）
 *
 * 帧结构（SU-03T 规范）：AA 55 <消息号> <参数> 55 AA
 * 参数长度由 smartpi.cn「串口输入」里配的参数类型决定，必须与下面
 * SU03T_PLAY_ARG 保持一致，否则模块认不出这一帧、不会出声：
 *     无参数 -> 0 字节，整帧 5 字节
 *     int    -> 4 字节，整帧 9 字节
 *     double -> 8 字节，整帧 13 字节
 * ------------------------------------------------------------------ */
#define SU03T_ARG_NONE      0
#define SU03T_ARG_INT       1
#define SU03T_ARG_DOUBLE    2

/* ⚠️ 改成你在平台上配的类型。默认 int（最常见，整帧 9 字节）。 */
#define SU03T_PLAY_ARG      SU03T_ARG_INT

enum voice_index
{
    /* 跌倒询问：「您是否需要帮助」。这个编号要同时对上平台「串口输入」里填的消息号。 */
    voice_idx_fall_ask = 9,

    /* 跌倒确认告警：「救命」。7 秒无人应答后循环播报，直到按 K3。 */
    voice_idx_fall_sos = 10,

    /* 环境异常：只剩「湿度超阈值」这一条还在用。
     * 词条文案：「环境异常」。与蜂鸣器每拍鸣叫同时进行。 */
    voice_idx_env_abnormal = 11,

    /* 温度超阈值：「温度异常请立即离开」。
     * 与「环境异常」的区别：这条要求老人**离开房间**，不只是提示，
     * 所以配红灯常亮 + 蜂鸣器持续鸣叫，与求助同级声响。 */
    voice_idx_temp_alarm = 12,

    /* 可燃气超阈值：「可燃气体异常请立即离开」。
     * 危险度高于温度，两条同时触发时优先播这条（见主循环的语音分级）。 */
    voice_idx_gas_alarm = 13,
};


void su03t_init(void);

/* 播报第 idx 条词条。词条内容是在 smartpi.cn 上配好的固定音频，
 * 这里只能选编号，不能临时合成任意句子（模块没有 TTS 能力）。
 * 未初始化时静默丢弃，不刷日志。 */
void su03t_play(unsigned char idx);

#endif
