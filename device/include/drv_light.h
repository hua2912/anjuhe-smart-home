#ifndef _DRV_LIGHT_H__
#define _DRV_LIGHT_H__

#include "stdbool.h"

/**
 * @brief 初始化 RGB 灯所用三路 PWM，初始化后保持熄灭
 */
void light_dev_init(void);

/**
 * @brief 设置 RGB 灯颜色（学原厂 b9_rgb_led，走 PWM 调占空比，因此能混色）
 * @param r 红 0~255
 * @param g 绿 0~255
 * @param b 蓝 0~255
 */
void light_set_rgb(unsigned char r, unsigned char g, unsigned char b);

/**
 * @brief 开关式控制：开 = 白色常亮，关 = 全灭（兼容原厂接口与云端 lightStatus）
 * @param state true 亮 false 灭
 */
void light_set_state(bool state);

/**
 * @brief 熄灭三色
 */
void light_off(void);

/**
 * @brief 当前是否点亮（三色中任一通道非 0 即为亮）
 */
int get_light_state(void);

#endif
