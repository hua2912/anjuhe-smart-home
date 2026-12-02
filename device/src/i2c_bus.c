/*
 * I2C0_M2 总线互斥实现。
 * 只是对 LOS_Mux 的薄封装，目的是让 SHT30/BH1750/MPU6050 三个驱动共用一把锁，
 * 避免跌倒判定线程（100Hz）和主线程（每 0.5~3s）在总线上互相插队。
 */

#include <stdio.h>

#include "i2c_bus.h"

#include "los_task.h"
#include "los_mux.h"

static UINT32 g_i2c_mux = 0;
static int g_i2c_mux_ready = 0;

/***************************************************************
* 函数名称: i2c_bus_init
* 说    明: 创建总线互斥锁
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void i2c_bus_init(void)
{
    if (g_i2c_mux_ready)
    {
        return;
    }

    if (LOS_MuxCreate(&g_i2c_mux) != LOS_OK)
    {
        printf("i2c_bus: mux create failed, bus will run unlocked\n");
        return;
    }

    g_i2c_mux_ready = 1;
}

/***************************************************************
* 函数名称: i2c_bus_lock
* 说    明: 获取总线锁（阻塞等待）
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void i2c_bus_lock(void)
{
    if (g_i2c_mux_ready)
    {
        (void)LOS_MuxPend(g_i2c_mux, LOS_WAIT_FOREVER);
    }
}

/***************************************************************
* 函数名称: i2c_bus_unlock
* 说    明: 释放总线锁
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void i2c_bus_unlock(void)
{
    if (g_i2c_mux_ready)
    {
        (void)LOS_MuxPost(g_i2c_mux);
    }
}
