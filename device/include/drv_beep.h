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

#ifndef __DRV_BEEP_H__
#define __DRV_BEEP_H__

#include <stdbool.h>

/* 板载蜂鸣器：GPIO0_PC5，由三极管驱动，接 EPWMDEV_PWM5_M0（风扇占用 PWM6_M0，不冲突） */

/**
 * @brief 初始化蜂鸣器所用 PWM 口，初始化后保持静音
 */
void beep_dev_init(void);

/**
 * @brief 开始鸣叫（非阻塞，调用后立刻返回）
 */
void beep_on(void);

/**
 * @brief 停止鸣叫（非阻塞，调用后立刻返回）
 */
void beep_off(void);

/**
 * @brief 鸣叫指定时长后自动停止（阻塞调用，时长内主线程不往下走）
 * @param ms 鸣叫毫秒数，建议 100~500，过长会占用主循环节拍
 */
void beep_beep(unsigned int ms);

/**
 * @brief 当前是否正在鸣叫
 */
bool beep_is_on(void);

#endif
