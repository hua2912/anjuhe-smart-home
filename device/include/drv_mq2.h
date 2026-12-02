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

#ifndef __DRV_MQ2_H__
#define __DRV_MQ2_H__

/* MQ-2 广谱可燃气体传感器，走 ADC（板载通道 4），与按键 ADC7 不冲突 */

/* 可燃气告警阈值（ppm）。屏上变红、声光告警、语音「环境异常」、云端上报
 * 全部共用这一处判定，改这里全部联动。
 *
 * ⚠️ 当前 500.0 是【演示值】（规格值 2000.0）。
 *    按驱动公式 ppm = 613.9*(Rs/R0)^-2.074 换算，ADC4 电压对应关系：
 *        干净空气 0.225V ≈ 20ppm      ← 上电校准基准
 *        500ppm   0.91V   ← 本阈值
 *        1000ppm  1.19V
 *        2000ppm  1.52V   ← 原规格阈值，现场基本吹不到
 *    取 500 的理由：是干净空气读数的 25 倍，日常温湿度漂移不会误报；
 *    打火机对着传感器放气 2~3 秒即可稳定越过。
 *    答辩结束务必改回 2000.0。 */
#define GAS_ALARM_PPM   500.0

/**
 * @brief 初始化 MQ-2 所用 ADC 通道
 * @return 0 成功，非 0 失败
 */
unsigned int mq2_dev_init(void);

/**
 * @brief 干净空气中校准 R0，必须在 mq2_dev_init() 之后、且传感器预热后调用
 */
void mq2_ppm_calibration(void);

/**
 * @brief 读取当前可燃气浓度
 * @return 浓度 ppm；未校准或读数异常时返回 0
 */
float get_mq2_ppm(void);

/**
 * @brief 校准是否成功（干净空气校准失败时上层应停用告警判断）
 */
int mq2_is_calibrated(void);

#endif
