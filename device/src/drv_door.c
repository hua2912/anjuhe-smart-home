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

#include "drv_door.h"

#include <stdio.h>

#include "iot_errno.h"
#include "iot_gpio.h"
#include "lz_hardware/pinctrl.h"   /* PinctrlSet / PULL_UP / MUX_FUNC0 */
#include "los_task.h"              /* LOS_Msleep：采样点之间要隔几毫秒 */
#include "los_tick.h"              /* LOS_TickCountGet：门开时长统计 */

/* 门磁接排针上的 GPIO0_PB0（已确认该引脚在本板排针引出）。
 * PB1 留给「声音检测模块 DO」，两者是成对的外接件，别挪作他用。 */
#define DOOR_GPIO_HANDLE   GPIO0_PB0

/* 开门时引脚的电平：
 *   1 = 高电平为「开」（常开型 NO 干簧管 + 上拉，市面最常见）
 *   0 = 低电平为「开」（常闭型 NC，z3 样例走的就是这种）
 * 上电后若屏幕显示的开关状态与门的实际状态相反，只改这一个宏，接线不用动。 */
#define DOOR_OPEN_LEVEL    1

/* 单次读取内部的采样：连续读 3 次，中间隔 3ms，总窗口 ≈6ms。
 * 干簧管吸合/释放的触点抖动大约持续 1~10ms，所以采样点必须拉开到毫秒级，
 * 否则 3 次都落在同一个抖动相位里，多数表决等于没做（z1 原厂 PIR 驱动就是
 * 连读 3 次不做延时，对开关量其实无效）。 */
#define DOOR_SAMPLE_TIMES  3
#define DOOR_SAMPLE_GAP_MS 3

/* 需要连续几拍读数一致才翻转状态。
 * 主循环在加速度页 500ms 一拍、其它页 3s 一拍，2 拍在页面上看约 1s，
 * 与真实门磁模块的上报延迟相当，肉眼无感。想更灵敏就改成 1。 */
#define DOOR_CONFIRM_CNT   2

static bool          s_open       = false;  /* 消抖后的稳定状态 */
static unsigned char s_confirm    = 0;      /* 瞬时值与当前状态不同的连续拍数 */
static unsigned int  s_open_since = 0;      /* 状态翻成「开」时的 tick，0 表示门关着 */

/***************************************************************
 * 函数名称: now_ms
 * 说    明: tick 转毫秒。本板 LOSCFG_BASE_CORE_TICK_PER_SECOND=1000，
 *           1 tick = 1ms；LOS_TickCountGet 返回 UINT64，截成 32 位够用 49 天，
 *           差值计算天然处理回绕。
 ***************************************************************/
static unsigned int now_ms(void)
{
    return (unsigned int)LOS_TickCountGet();
}

/***************************************************************
 * 函数名称: door_dev_init
 * 说    明: 初始化门磁引脚：内部上拉 + 输入方向，并读一次开机状态
 ***************************************************************/
void door_dev_init(void)
{
    IoTGpioInit(DOOR_GPIO_HANDLE);

    /* IoTGpioInit 内部走的是 PinctrlSet(..., PULL_KEEP, ...)，上拉与否
     * 沿用 bootloader 的配置，不保证是上拉。干簧管一端直接接地时，
     * 若没有上拉，开门后引脚就是悬空的，读数会随温漂乱跳
     * （表现是屏上的门窗状态自己闪）。这里显式改成内部上拉，
     * 省掉外部那颗 10k 电阻。 */
    PinctrlSet(DOOR_GPIO_HANDLE, MUX_FUNC0, PULL_UP, DRIVE_LEVEL0);

    IoTGpioSetDir(DOOR_GPIO_HANDLE, IOT_GPIO_DIR_IN);

    s_open       = door_read_raw_open();
    s_confirm    = 0;
    s_open_since = s_open ? now_ms() : 0;

    printf("door: init, %s (pb0)\r\n", s_open ? "OPEN" : "CLOSED");
}

/***************************************************************
 * 函数名称: door_read_raw_open
 * 说    明: 读 3 次取多数，采样点间隔 3ms，覆盖触点抖动窗口；不做状态消抖
 * 参    数: 无
 * 返 回 值: true 门开，false 门关
 ***************************************************************/
bool door_read_raw_open(void)
{
    int hit = 0;
    int i = 0;

    for (i = 0; i < DOOR_SAMPLE_TIMES; i++)
    {
        IotGpioValue value = IOT_GPIO_VALUE0;

        if (i > 0)
        {
            LOS_Msleep(DOOR_SAMPLE_GAP_MS);
        }

        if (IoTGpioGetInputVal(DOOR_GPIO_HANDLE, &value) != IOT_SUCCESS)
        {
            continue;
        }

        /* 把「读到高」和「高代表开」两种情况折算成同一个布尔，避免写两套分支 */
        if ((value == IOT_GPIO_VALUE1) == (DOOR_OPEN_LEVEL != 0))
        {
            hit++;
        }
    }

    return (hit * 2 > DOOR_SAMPLE_TIMES);
}

/***************************************************************
 * 函数名称: door_poll
 * 说    明: 状态消抖。瞬时值与当前稳定状态不同的拍数达到 DOOR_CONFIRM_CNT
 *           才翻转，中途恢复则计数清零——避免门没关严时屏幕来回跳。
 * 参    数: 无
 * 返 回 值: 消抖后的稳定状态：true 门开，false 门关
 ***************************************************************/
bool door_poll(void)
{
    bool raw = door_read_raw_open();

    if (raw == s_open)
    {
        /* 与当前状态一致，计数清掉 */
        s_confirm = 0;
        return s_open;
    }

    if (s_confirm < DOOR_CONFIRM_CNT)
    {
        s_confirm++;
    }

    if (s_confirm >= DOOR_CONFIRM_CNT)
    {
        s_open       = raw;
        s_confirm    = 0;
        s_open_since = s_open ? now_ms() : 0;
        printf("door: %s\r\n", s_open ? "OPEN" : "CLOSED");
    }

    return s_open;
}

/**
 * 当前门是否打开 —— 返回的是**消抖后的稳定值**，不是 GPIO 原始电平。
 *
 * 读这个值不加锁也不重采样：s_open 只由 door_poll() 更新，其他线程读一个 bool
 * 在 32 位 MCU 上是原子的。所以调用方必须在主循环里先 door_poll() 再用它，
 * 否则读到的是上一拍（最长 3ms 前）的状态。
 */
bool door_is_open(void)
{
    return s_open;
}

/***************************************************************
 * 函数名称: door_open_ms
 * 说    明: 门已开启的持续时长（毫秒）；门关着返回 0
 *
 *           两个用途：
 *             ① FR-4「长时间无活动」的前置判断——门开着就不该算无活动，
 *                否则老人出门买菜 4 小时会被误报成「跌倒无人响应」；
 *             ② 后续「门开超时提醒」（门开 > 5 分钟可给个轻提示）。
 * 参    数: 无
 * 返 回 值: 毫秒
 ***************************************************************/
unsigned int door_open_ms(void)
{
    if (!s_open || (s_open_since == 0))
    {
        return 0;
    }

    return now_ms() - s_open_since;
}
