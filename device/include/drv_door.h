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

#ifndef __DRV_DOOR_H__
#define __DRV_DOOR_H__

#include <stdbool.h>

/* 门磁（干簧管）接 GPIO0_PB0，用开发板排针引出。
 *
 * 有磁铁（门关）→ 簧片吸合 → 引脚接地 → 低电平
 * 磁铁离开（门开）→ 簧片断开 → 内部上拉把引脚拉到 3.3V → 高电平
 *
 * 驱动初始化时会把引脚显式设成**内部上拉**（IoTGpioInit 默认是 PULL_KEEP，
 * 上拉与否取决于 bootloader，不保证）。所以两线干簧管可以直接一端接 GND、
 * 一端接 PB0，不用外挂 10k 电阻；三线模块（VCC/GND/DO）则 DO 直接接 PB0。
 *
 * 若上电后屏幕显示与门的实际状态相反，说明买到的是常闭型（NC），
 * 把 drv_door.c 里的 DOOR_OPEN_LEVEL 改成 0 即可，接线不用动。 */

/**
 * @brief 初始化门磁输入引脚（内部上拉 + 输入方向），并读一次初始状态
 */
void door_dev_init(void);

/**
 * @brief 瞬时读一次（3 次采样多数表决，抑制毛刺），不做状态消抖，供调试打印用
 * @return true 门开，false 门关
 */
bool door_read_raw_open(void);

/**
 * @brief 主循环每约 100ms 调一次：连续 3 拍读数一致才认定状态翻转（≈300ms 消抖）
 * @return 消抖后的稳定状态：true 门开，false 门关
 */
bool door_poll(void);

/**
 * @brief 取上一次 door_poll() 的结果，不采样
 */
bool door_is_open(void);

/**
 * @brief 门从「关」变「开」起已经持续了多少毫秒；门关着返回 0
 *
 * FR-4「长时间无活动」要用它判断人在不在家：门开着就不该算「无活动」，
 * 否则老人出门买菜 4 小时就会被误报成跌倒无人响应。
 */
unsigned int door_open_ms(void);

#endif
