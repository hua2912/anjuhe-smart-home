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

/*
 * MQ-2 可燃气驱动 —— 公式与流程对齐原厂 c1_gas_sensor 例程（src/mq2.c）：
 *   Rs  = (5 - V) / V * RL
 *   R0  = Rs / (CAL_PPM / 613.9) ^ (1 / -2.074)
 *   ppm = 613.9 * (Rs / R0) ^ -2.074
 * 与原厂唯一的差别：V 贴 0V 时不做除法（否则会算出 inf/NaN），本次校准直接跳过。
 */

#include "drv_mq2.h"

#include <stdio.h>
#include <stdbool.h>
#include <math.h>

#include "iot_errno.h"
#include "iot_adc.h"

#define MQ2_ADC_CHANNEL 4       /* 板载 MQ-2 接 ADC4（按键用 ADC7，互不影响）*/
#define CAL_PPM         20.0f   /* 校准环境 ppm（干净空气）*/
#define RL              1.0f    /* 负载电阻 1kΩ */

#define ADC_VREF        3.3f
#define ADC_FULL        1024.0f

static float g_r0 = 0.0f;       /* 元件在干净空气中的阻值 */

static float adc_get_voltage(void)
{
    unsigned int data = 0;

    if (IoTAdcGetVal(MQ2_ADC_CHANNEL, &data) != IOT_SUCCESS)
    {
        return 0.0f;
    }

    return (float)(data * ADC_VREF / ADC_FULL);
}

unsigned int mq2_dev_init(void)
{
    if (IoTAdcInit(MQ2_ADC_CHANNEL) != IOT_SUCCESS)
    {
        printf("%s: MQ-2 ADC init fail\n", __func__);
        return 1;
    }

    return 0;
}

/**
 * @brief 干净空气中校准 R0（对应原厂 mq2_ppm_calibration）
 *        电压贴 0V 说明没接好/没上电，不做除法直接返回，由调用方稍后重试。
 */
void mq2_ppm_calibration(void)
{
    float voltage = adc_get_voltage();
    float rs;

    if (voltage < 0.01f)
    {
        printf("mq2: 校准跳过，ADC4 读到 %dmV\n", (int)(voltage * 1000.0f));
        return;
    }

    rs = (5.0f - voltage) / voltage * RL;

    g_r0 = rs / powf(CAL_PPM / 613.9f, 1.0f / -2.074f);

    printf("mq2: 校准 V=%dmV Rs=%dmOhm R0=%dmOhm\n",
           (int)(voltage * 1000.0f), (int)(rs * 1000.0f), (int)(g_r0 * 1000.0f));
}

/**
 * @brief 读取当前浓度（对应原厂 get_mq2_ppm）
 */
float get_mq2_ppm(void)
{
    float voltage;
    float rs;
    float ppm;

    if (g_r0 <= 0.0f)
    {
        return 0.0f;
    }

    voltage = adc_get_voltage();
    if (voltage < 0.01f)
    {
        return 0.0f;
    }

    rs = (5.0f - voltage) / voltage * RL;
    if (rs <= 0.0f)
    {
        return 0.0f;
    }

    ppm = 613.9f * powf(rs / g_r0, -2.074f);

    if (ppm < 0.0f)
    {
        ppm = 0.0f;
    }
    if (ppm > 10000.0f)     /* 超出量程按上限显示，避免天文数字上屏 */
    {
        ppm = 10000.0f;
    }

    return ppm;
}

/**
 * @brief 是否已完成 R0 校准（1=已校准，0=还没）
 *
 * 给上层区分「真的是 0 ppm」和「还没校准所以读不出浓度」：
 * MQ-2 上电需要预热几分钟，校准前 get_mq2_ppm() 恒返回 0，
 * 如果直接把这个 0 当读数上屏/上云，看起来像"空气很干净"，
 * 实际是传感器还没准备好。用这个标志可以显示"预热中"。
 */
int mq2_is_calibrated(void)
{
    return (g_r0 > 0.0f) ? 1 : 0;
}
