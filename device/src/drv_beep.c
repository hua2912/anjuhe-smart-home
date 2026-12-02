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

#include <stdio.h>

#include "drv_beep.h"
#include "iot_pwm.h"
#include "los_task.h"

/* 蜂鸣器接 GPIO0_PC5，对应 PWM5_M0。
 * 板上是三极管驱动的有源蜂鸣器：三极管导通即响，占空比越高等效电压越高、声音越大。
 * 参照原厂 b7_beep 示例，原厂用 duty=10 听个响，这里给 50 让声音明确。 */
#define BEEP_PWM_HANDLE     EPWMDEV_PWM5_M0
#define BEEP_DUTY           50      /* 占空比 %，1~99 */
#define BEEP_FREQ           1000    /* 频率 Hz，有源蜂鸣器对频率不敏感 */

static bool g_beep_on = false;

/***************************************************************
* 函数名称: beep_dev_init
* 说    明: 初始化蜂鸣器 PWM，初始化后保持静音
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void beep_dev_init(void)
{
    unsigned int ret = IoTPwmInit(BEEP_PWM_HANDLE);

    if (ret != 0)
    {
        printf("beep: IoTPwmInit failed, port=%d ret=%u\n", BEEP_PWM_HANDLE, ret);
    }

    /* 有些平台上电后 PWM 处于已使能状态，这里先停一次，避免开机就响 */
    IoTPwmStop(BEEP_PWM_HANDLE);
    g_beep_on = false;
}

/***************************************************************
* 函数名称: beep_on
* 说    明: 开始鸣叫，非阻塞
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void beep_on(void)
{
    if (g_beep_on == true)
    {
        return;
    }

    if (IoTPwmStart(BEEP_PWM_HANDLE, BEEP_DUTY, BEEP_FREQ) != 0)
    {
        printf("beep: IoTPwmStart failed\n");
        return;
    }

    g_beep_on = true;
}

/***************************************************************
* 函数名称: beep_off
* 说    明: 停止鸣叫，非阻塞
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void beep_off(void)
{
    if (g_beep_on == false)
    {
        return;
    }

    IoTPwmStop(BEEP_PWM_HANDLE);
    g_beep_on = false;
}

/***************************************************************
* 函数名称: beep_beep
* 说    明: 鸣叫指定时长后停止（阻塞）
* 参    数: ms 鸣叫毫秒数
* 返 回 值: 无
***************************************************************/
void beep_beep(unsigned int ms)
{
    beep_on();
    LOS_Msleep(ms);
    beep_off();
}

/***************************************************************
* 函数名称: beep_is_on
* 说    明: 查询当前是否正在鸣叫
* 参    数: 无
* 返 回 值: true 正在响
***************************************************************/
bool beep_is_on(void)
{
    return g_beep_on;
}
