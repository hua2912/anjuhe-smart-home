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

#ifndef __DRV_PIR_H__
#define __DRV_PIR_H__

#include <stdbool.h>

/* 人体红外（HC-SR501 类模块）输出接 GPIO0_PA3，高电平=检测到人体活动 */

/**
 * @brief 初始化人体红外输入引脚
 */
void pir_dev_init(void);

/**
 * @brief 读取当前是否有人体活动（内部做 3 次采样多数表决，抑制毛刺）
 * @return true 有人，false 无人
 */
bool pir_read_active(void);

#endif
