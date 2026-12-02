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
#include <stdint.h>
#include <math.h>

#include "drv_mpu6050.h"
#include "i2c_bus.h"    /* 与主线程的 SHT30/BH1750 共用 I2C0_M2，事务必须串行化 */

#include "iot_i2c.h"
#include "iot_errno.h"
#include "los_task.h"

/* 与 SHT30、BH1750 同一条 I2C0_M2 总线，靠地址区分 */
#define MPU6050_I2C_PORT        EI2C0_M2
#define MPU6050_I2C_ADDRESS     0x68
#define MPU6050_I2C_FREQ        EI2C_FRE_400K

#define MPU6050_RA_ACCEL_XOUT_H 0x3B
#define MPU6050_RA_CONFIG       0x1A
#define MPU6050_RA_SMPLRT_DIV   0x19
#define MPU6050_RA_ACCEL_CONFIG 0x1C
#define MPU6050_RA_PWR_MGMT_1   0x6B
#define MPU6050_RA_WHO_AM_I     0x75

/* ACCEL_CONFIG 的 AFS_SEL=3 → ±16g，灵敏度 2048 LSB/g */
#define MPU6050_AFS_SEL_16G     0x18
#define MPU6050_LSB_PER_G       2048.0f

/* 采样配置按跌倒检测（FR-2.5）的要求来：
 *   - SMPLRT_DIV = 9  → 陀螺输出 1kHz / (1+9) = 100Hz
 *     需求文档 FR-1.7 明确跌倒监测态要 100Hz；冲击峰值只持续 10~30ms，50Hz 会整段漏采
 *   - DLPF_CFG = 2    → 加速度带宽约 94Hz
 *     原来用 4（约 20Hz）是为了滤电机噪声，但 20Hz 带宽的上升时间约 50ms，
 *     会把 10~30ms 的冲击峰值抹平（真实 3g 可能只剩 1.5g），低于 2.5g 阈值就漏判。
 *     代价是静止时显示值抖动略大，可接受（屏幕 3s 才读一次）。 */
#define MPU6050_DLPF_CFG_FALL   0x02
#define MPU6050_SMPLRT_DIV_FALL 9

static int g_mpu6050_ready = 0;

/***************************************************************
* 函数名称: mpu6050_write_reg
* 说    明: 写一个寄存器
* 参    数: reg 寄存器地址  value 写入值
* 返 回 值: 0 成功 -1 失败
***************************************************************/
static int mpu6050_write_reg(uint8_t reg, uint8_t value)
{
    uint8_t buf[2] = {reg, value};
    int ret = 0;

    i2c_bus_lock();
    if (IoTI2cWrite(MPU6050_I2C_PORT, MPU6050_I2C_ADDRESS, buf, 2) != IOT_SUCCESS)
    {
        ret = -1;
    }
    i2c_bus_unlock();

    return ret;
}

/***************************************************************
* 函数名称: mpu6050_read_regs
* 说    明: 连续读若干寄存器
* 参    数: reg 起始寄存器  buf 缓冲区  len 长度
* 返 回 值: 0 成功 -1 失败
***************************************************************/
static int mpu6050_read_regs(uint8_t reg, uint8_t *buf, uint16_t len)
{
    int ret = 0;

    /* 「写寄存器地址 + 读数据」必须是一段不可打断的事务，整对加锁 */
    i2c_bus_lock();

    if (IoTI2cWrite(MPU6050_I2C_PORT, MPU6050_I2C_ADDRESS, &reg, 1) != IOT_SUCCESS)
    {
        ret = -1;
    }
    else if (IoTI2cRead(MPU6050_I2C_PORT, MPU6050_I2C_ADDRESS, buf, len) != IOT_SUCCESS)
    {
        ret = -1;
    }

    i2c_bus_unlock();

    return ret;
}

/***************************************************************
* 函数名称: mpu6050_dev_init
* 说    明: mpu6050初始化
* 参    数: 无
* 返 回 值: 0 成功；1 芯片未接/读不到 WHO_AM_I
***************************************************************/
unsigned int mpu6050_dev_init(void)
{
    uint8_t who_am_i = 0;

    /* 总线通常已由 i2c_dev_init() 初始化过，这里再调一次保证本驱动可独立使用；
     * 重复初始化是幂等的，失败也不影响后续（总线可能已经好了）。 */
    (void)IoTI2cInit(MPU6050_I2C_PORT, MPU6050_I2C_FREQ);

    /* 原厂要求：上电后要等一段时间再配置，否则断电再上电时数据可能出错 */
    LOS_Msleep(1000);

    if (mpu6050_read_regs(MPU6050_RA_WHO_AM_I, &who_am_i, 1) != 0 || who_am_i != 0x68)
    {
        printf("mpu6050: not found, WHO_AM_I=0x%02X\n", who_am_i);
        g_mpu6050_ready = 0;
        return 1;
    }

    mpu6050_write_reg(MPU6050_RA_PWR_MGMT_1, 0x80);   /* 复位 */
    LOS_Msleep(100);
    mpu6050_write_reg(MPU6050_RA_PWR_MGMT_1, 0x00);   /* 唤醒，用内部 8M 时钟 */
    /* 先开 DLPF 再设分频：SMPLRT_DIV 只在 DLPF_CFG != 0 时生效 */
    mpu6050_write_reg(MPU6050_RA_CONFIG, MPU6050_DLPF_CFG_FALL);
    mpu6050_write_reg(MPU6050_RA_SMPLRT_DIV, MPU6050_SMPLRT_DIV_FALL);
    mpu6050_write_reg(MPU6050_RA_ACCEL_CONFIG, MPU6050_AFS_SEL_16G);

    g_mpu6050_ready = 1;
    printf("mpu6050: init ok, range +-16g, odr 100Hz, dlpf ~94Hz\n");

    return 0;
}

/***************************************************************
* 函数名称: mpu6050_is_ready
* 说    明: 芯片是否可用
* 参    数: 无
* 返 回 值: 1 可用 0 不可用
***************************************************************/
int mpu6050_is_ready(void)
{
    return g_mpu6050_ready;
}

/***************************************************************
* 函数名称: mpu6050_read_accel
* 说    明: 读取三轴加速度原始值
* 参    数: xyz 输出 3 个 short
* 返 回 值: 0 成功 -1 失败
***************************************************************/
int mpu6050_read_accel(short *xyz)
{
    uint8_t buf[6] = {0};

    if (g_mpu6050_ready == 0 || xyz == NULL)
    {
        return -1;
    }

    if (mpu6050_read_regs(MPU6050_RA_ACCEL_XOUT_H, buf, 6) != 0)
    {
        return -1;
    }

    /* 高字节在前；buf 是 uint8_t，左移后强转 short 才能保留符号位 */
    xyz[0] = (short)((buf[0] << 8) | buf[1]);
    xyz[1] = (short)((buf[2] << 8) | buf[3]);
    xyz[2] = (short)((buf[4] << 8) | buf[5]);

    return 0;
}

/***************************************************************
* 函数名称: mpu6050_read_accel_g
* 说    明: 读取三轴加速度并换算成 g
* 参    数: ax/ay/az 输出，单位 g
* 返 回 值: 0 成功 -1 失败
***************************************************************/
int mpu6050_read_accel_g(float *ax, float *ay, float *az)
{
    short raw[3] = {0};

    if (mpu6050_read_accel(raw) != 0)
    {
        return -1;
    }

    if (ax != NULL)
    {
        *ax = raw[0] / MPU6050_LSB_PER_G;
    }
    if (ay != NULL)
    {
        *ay = raw[1] / MPU6050_LSB_PER_G;
    }
    if (az != NULL)
    {
        *az = raw[2] / MPU6050_LSB_PER_G;
    }

    return 0;
}

/***************************************************************
* 函数名称: mpu6050_read_accel_mag
* 说    明: 合加速度模值，静止约 1.0g
* 参    数: 无
* 返 回 值: 模值 g；失败 -1.0
***************************************************************/
float mpu6050_read_accel_mag(void)
{
    float ax = 0.0f;
    float ay = 0.0f;
    float az = 0.0f;

    if (mpu6050_read_accel_g(&ax, &ay, &az) != 0)
    {
        return -1.0f;
    }

    return sqrtf(ax * ax + ay * ay + az * az);
}
