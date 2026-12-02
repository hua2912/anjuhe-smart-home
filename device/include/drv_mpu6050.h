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

#ifndef __DRV_MPU6050_H__
#define __DRV_MPU6050_H__

/* MPU6050 与 SHT30(0x44)、BH1750(0x23) 挂在同一条 I2C0_M2 上，地址 0x68，互不冲突。
 * 量程配成 ±16g（2048 LSB/g）。 */

/**
 * @brief 初始化 MPU6050（内部含约 1s 上电稳定延时）
 * @return 0 成功；非 0 失败（读不到 WHO_AM_I，或芯片未接）
 */
unsigned int mpu6050_dev_init(void);

/**
 * @brief 芯片是否可用（初始化成功且未被判定为掉线）
 * @return 1 可用 0 不可用
 */
int mpu6050_is_ready(void);

/**
 * @brief 读取三轴加速度原始值
 * @param xyz 输出 3 个 short（±16g 量程下 2048 LSB = 1g）
 * @return 0 成功 -1 失败（芯片未就绪或 I2C 读失败）
 */
int mpu6050_read_accel(short *xyz);

/**
 * @brief 读取三轴加速度，换算成 g
 * @param ax/ay/az 输出，单位 g（静止平放时 az 约 ±1.0，具体符号看安装方向）
 * @return 0 成功 -1 失败
 */
int mpu6050_read_accel_g(float *ax, float *ay, float *az);

/**
 * @brief 合加速度模值 |a| = sqrt(ax²+ay²+az²)，静止时约 1.0g，用于判断剧烈运动/跌落
 * @return 模值 g；失败返回 -1.0
 */
float mpu6050_read_accel_mag(void);

#endif
