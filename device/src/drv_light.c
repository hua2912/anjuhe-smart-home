#include <stdio.h>

#include "drv_light.h"
#include "iot_pwm.h"

/* RGB 三色走 PWM（参照原厂 b9_rgb_led）：PWM 能调占空比，因此可以混色，
 * 而不是像原来那样只当三个 GPIO 开关用。
 *   R = EPWMDEV_PWM1_M1 = GPIO0_PB5
 *   G = EPWMDEV_PWM7_M1 = GPIO1_PD0
 *   B = EPWMDEV_PWM0_M1 = GPIO0_PB4
 * 三路都是 M1 组，与蜂鸣器 PWM5_M0(PC5)、风扇 PWM6_M0(PC6) 不在同一组，不冲突。 */
#define LED_R_PWM_HANDLE    EPWMDEV_PWM1_M1
#define LED_G_PWM_HANDLE    EPWMDEV_PWM7_M1
#define LED_B_PWM_HANDLE    EPWMDEV_PWM0_M1

/* 有源驱动对频率不敏感，1kHz 与原厂一致 */
#define LED_PWM_FREQ        1000

static unsigned char g_r = 0;
static unsigned char g_g = 0;
static unsigned char g_b = 0;

/***************************************************************
* 函数名称: light_set_channel
* 说    明: 设置单个颜色通道
* 参    数: handle PWM 口  value 亮度 0~255，0 表示该通道熄灭
* 返 回 值: 无
***************************************************************/
static void light_set_channel(unsigned int handle, unsigned char value)
{
    unsigned int duty;

    /* 0 必须走 Stop：IoTPwmStart 的 duty 有效区间是 1~99，
     * 传 0 无效，传 1 又会留一点微光。 */
    if (value == 0)
    {
        IoTPwmStop(handle);
        return;
    }

    /* 0~255 线性映射到 1~99 */
    duty = ((unsigned int)value * 99) / 255;
    if (duty < 1)
    {
        duty = 1;
    }

    IoTPwmStart(handle, duty, LED_PWM_FREQ);
}

/***************************************************************
* 函数名称: light_dev_init
* 说    明: rgb灯设备初始化，初始化后保持熄灭
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void light_dev_init(void)
{
    unsigned int ret;

    ret = IoTPwmInit(LED_R_PWM_HANDLE);
    if (ret != 0)
    {
        printf("light: IoTPwmInit R failed, ret=%u\n", ret);
    }

    ret = IoTPwmInit(LED_G_PWM_HANDLE);
    if (ret != 0)
    {
        printf("light: IoTPwmInit G failed, ret=%u\n", ret);
    }

    ret = IoTPwmInit(LED_B_PWM_HANDLE);
    if (ret != 0)
    {
        printf("light: IoTPwmInit B failed, ret=%u\n", ret);
    }

    light_off();
}

/***************************************************************
* 函数名称: light_set_rgb
* 说    明: 设置RGB灯颜色
* 参    数: r/g/b 各通道亮度 0~255
* 返 回 值: 无
***************************************************************/
void light_set_rgb(unsigned char r, unsigned char g, unsigned char b)
{
    /* 颜色没变就不动硬件：主循环 3s 一拍，重复 IoTPwmStart 会把 HAL 日志刷满 */
    if (r == g_r && g == g_g && b == g_b)
    {
        return;
    }

    light_set_channel(LED_R_PWM_HANDLE, r);
    light_set_channel(LED_G_PWM_HANDLE, g);
    light_set_channel(LED_B_PWM_HANDLE, b);

    g_r = r;
    g_g = g;
    g_b = b;
}

/***************************************************************
* 函数名称: light_off
* 说    明: 熄灭RGB灯
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void light_off(void)
{
    light_set_rgb(0, 0, 0);
}

/***************************************************************
* 函数名称: light_set_state
* 说    明: 开关式控制灯状态
* 参    数: bool state true：白色常亮 false：熄灭
* 返 回 值: 无
***************************************************************/
void light_set_state(bool state)
{
    if (state == true)
    {
        light_set_rgb(255, 255, 255);
    }
    else
    {
        light_off();
    }
}

/***************************************************************
* 函数名称: get_light_state
* 说    明: 获取灯状态
* 参    数: 无
* 返 回 值: 1 点亮 0 熄灭
***************************************************************/
int get_light_state(void)
{
    return (g_r != 0 || g_g != 0 || g_b != 0) ? 1 : 0;
}
