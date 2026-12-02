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

#include "drv_pir.h"

#include <stdio.h>

#include "iot_errno.h"
#include "iot_gpio.h"

#define PIR_GPIO_HANDLE   GPIO0_PA3
#define PIR_SAMPLE_TIMES  3     /* 3 次采样，>=2 次为高才判定有人 */

void pir_dev_init(void)
{
    IoTGpioInit(PIR_GPIO_HANDLE);
    IoTGpioSetDir(PIR_GPIO_HANDLE, IOT_GPIO_DIR_IN);
}

/**
 * 读一次人体活动：3 次采样、>=2 次为高才判「有人」。
 *
 * 为什么是多数表决：PIR 输出在触发沿附近会抖，单次读取可能碰到毛刺。
 * 连读 3 次取多数能滤掉 GPIO 层面的偶发误码（代价是几微秒，可忽略）。
 *
 * ⚠️ 这**不是**物理意义上的消抖 —— 三次读取之间没有延时，挡不住持续几十毫秒的
 *    电平抖动。真正的稳定性来自 PIR 模块自己的跳线设置：必须设成「不可重复触发(L)」，
 *    否则人一直在动时输出会反复翻转，门开昏迷规则里的"20 秒无翻转"会把它当成
 *    "没动静"，反而误报。
 *
 * 返回值只表示"这一拍有没有人"，不做任何时间累积；连续活动/长时间无活动
 * 都由调用方（主循环里的 g_pir_last + g_pir_change_tick）自己跟踪。
 */
bool pir_read_active(void)
{
    int high = 0;

    for (int i = 0; i < PIR_SAMPLE_TIMES; i++)
    {
        IotGpioValue value = IOT_GPIO_VALUE0;

        if (IoTGpioGetInputVal(PIR_GPIO_HANDLE, &value) != IOT_SUCCESS)
        {
            continue;
        }

        if (value == IOT_GPIO_VALUE1)
        {
            high++;
        }
    }

    return (high * 2 > PIR_SAMPLE_TIMES);
}
