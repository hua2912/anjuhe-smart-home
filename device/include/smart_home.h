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

#ifndef __SMART_HOME_H__
#define __SMART_HOME_H__

#include <stdint.h>
#include <stdbool.h>


void i2c_dev_init(void);
void bh1750_read_data(double *dat);
void sht30_read_data(double *temp, double *humi);

// void light_dev_init(void);
// void light_set_pwm(unsigned int duty);
// void light_set_state(bool state);

// void motor_dev_init(void);
// void motor_set_pwm(unsigned int duty);
// void motor_set_state(bool state);

void lcd_dev_init(void);
/* 环境异常阈值：超标时屏上该行文字变红、RGB 灯变红。
 * 光照不在此列——光照的语义是"太暗才需要补光"，方向与"超标"相反。 */

/* 高温上限：当前取 40.0（需求规格值 50.0）。
 * 取 40 的理由：人体可耐受的舒适上限约 32~35℃，但夏季无空调的室内 36~38℃
 *    并不罕见，按 35 判会在整个夏天连续报警，家属第一件事就是把提醒关掉。
 *    40℃ 才是「室内真的出了问题」——暖气失控、密闭暴晒、发热源旁，
 *    到这个温度老人已有中暑风险，报警才值得打断人。
 *    演示时用吹风机热风档对着 SHT30 吹十几秒即可越过。
 * ⚠️ 这里只是编译期默认值：运行时判定用 g_temp_alarm_c（见下方），
 *    云端下发过阈值时以 device_threshold.temp_high 为准，会被覆盖。
 *    所以改这里的同时必须改服务端 anjuhe.alert.temp-alarm-c 与库里的 temp_high，
 *    否则设备联网后会被云端改回旧值。 */
#define TEMP_ALARM_C        40.0

/* 低温告警门限：低于这个值同样是「温度异常」，方向相反但后果一样严重。
 * 为什么低温也要报：独居老人家里暖气坏了、窗户忘了关，室温掉到 0℃ 以下
 * 会直接引发低体温症，而老人对寒冷的感知本身就在退化，不会主动喊冷——
 * 这是"比热更危险"的一侧，因为热了人会难受，冷到一定程度人反而想睡。
 * ⚠️ 门限取 **0℃**：低于冰点是明确的危险信号，且误报少——
 *    冬季开窗通风、暖气波动都可能让室温短暂低于 10℃，门槛设高会一直挂着「环境异常」。
 *    服务端 anjuhe.alert.temp-alarm-low-c 必须与此处一致，否则会出现「板子红了云端不报」。
 * 阈值被两处共用：smart_home.c:495（屏上变红）、example.c（声光与语音）。 */
#define TEMP_ALARM_LOW_C    0.0

/* 湿度上限：当前取 80.0（需求规格值 90.0，早期演示值 60.0）。
 * 为什么放宽到 80：60% 是舒适上限而不是危险上限，梅雨季南方室内长期 65~75%，
 *    按 60 判会连着报好几天，家属很快就把提醒关掉——噪音比漏报更能毁掉这个功能。
 *    80 仍能覆盖真正危险的高湿（霉变、结露、漏水初期），现场哈气也够越过。
 * 阈值被三处共用：smart_home.c:516（屏上变红）、example.c（声光与语音），
 * 改这一个宏全部联动，不会出现"屏上红了但不报警"的不一致。
 * ⚠️ 同温度一样，运行时用 g_humi_alarm_pct，云端下发会覆盖此默认值。 */
#define HUMI_ALARM_PCT      80.0

/* ------------------------------------------------------------------
 * 运行时阈值（可被云端「消息下发」动态修改）
 *
 * 默认值 = 上面的宏；**掉电不保存**，重启回到编译期默认值。
 * 修改入口只有一个：threshold_apply()，它做范围校验，越界整组拒绝。
 *
 * 为什么不能直接改宏：宏是编译期的，App 改不了；
 * 也不能让外部随手写全局变量 —— 一个 0 度或 5000ppm 的误设会让告警彻底失效。
 * ------------------------------------------------------------------ */
extern double g_temp_alarm_c;     /* 温度上限 ℃   ，默认 TEMP_ALARM_C */
extern double g_humi_alarm_pct;   /* 湿度上限 %RH ，默认 HUMI_ALARM_PCT */
extern double g_gas_alarm_ppm;    /* 可燃气上限 ppm，默认 GAS_ALARM_PPM */

/* 应用一组新阈值；任一越界则整组不生效并返回 false（不做部分更新） */
bool threshold_apply(double temp_high, double humi_high, double gas_high);

void lcd_show_ui(void);
void lcd_set_temperature(double temperature);
void lcd_set_humidity(double humidity);
void lcd_set_illumination(double illumination);
void lcd_set_gas(double ppm);
void lcd_set_presence(bool present);
/* 门窗磁状态（GPIO0_PB0），第 3 页最后一行显示「门窗打开 / 门窗关闭」 */
void lcd_set_door(bool open);
void lcd_set_accel(float x, float y, float z, float mag);
void lcd_set_auto_state(bool state);

/* 配网页用的设备 URL：cfg_service_thread 拿到 IP 后写入，
 * 第 4 页把它显示出来，手机碰 NFC 或被微信劫持时也能手动打开浏览器配网。 */
void lcd_set_cfg_ip(const char *ip);

/* 老人首页（第 1 页）的环境状态：主线程把 any_alarm 写进来，
 * 屏幕据此显示「环境正常 / 环境异常」，异常时整屏红绿交替闪烁。 */
void lcd_set_env_abnormal(bool abnormal);

/* 是否正处于老人首页闪烁态（首页 + 异常），主线程据此收紧刷新间隔以形成可见闪烁。 */
bool smart_home_flash_active(void);

/* 当前页码（0=首页 1=环境数据 2=加速度 3=配网）。
 * 主线程用它给加速度页单独收紧刷新间隔：加速度变化快，3s 刷一次会显得读数"迟钝"。 */
int smart_home_get_page(void);

void smart_home_su03t_cmd_process(int su03t_cmd);
void smart_home_iot_cmd_process(int iot_cmd);
void smart_home_key_process(int key_no);

/* 手动报警（按键触发）当前是否开启，主线程据此决定红绿灯与蜂鸣器 */
bool smart_home_get_manual_alarm(void);

/* 关闭手动报警（不切换、直接置 OFF）。
 * 用于 K3 取消跌倒告警时顺手把叠加的求助也停掉——否则一次按键只停了跌倒，
 * 蜂鸣器还在为求助继续响，现场会以为"按键没用"。 */
void smart_home_clear_manual_alarm(void);

#endif
