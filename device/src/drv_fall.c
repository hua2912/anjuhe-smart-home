/*
 * FR-2.5 跌倒判定：失重 → 冲击 → 冲击后静止 三阶段状态机。
 *
 * 全部在开发板本地完成，不依赖云端、不上传原始数据（需求文档 §9）。
 * 本模块只负责「判出来并置事件」，不直接声光报警 ——
 * FR-2.6 的语音二次确认（15s 应答窗口）留待后续接入，由调用方决定处置方式。
 */

#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <math.h>

#include "drv_fall.h"
#include "drv_mpu6050.h"

#include "los_task.h"
#include "los_tick.h"

/* 100Hz 采样（需求文档 FR-1.7：跌倒监测态统一 100Hz，50Hz 会漏掉 10~30ms 的冲击峰值）。
 * 本板 LOSCFG_BASE_CORE_TICK_PER_SECOND = 1000，1 tick = 1ms，所以 LOS_Msleep(10) 即 10ms。 */
#define FALL_SAMPLE_MS      10

#define FALL_TASK_STACK     3072
#define FALL_TASK_PRIO      20      /* 高于主线程（24），保证采样节拍不被屏幕刷新拖走 */

typedef enum
{
    FS_IDLE = 0,
    FS_FREEFALL,      /* ① 失重进行中 */
    FS_WAIT_IMPACT,   /* ① 已成立，等 ② */
    FS_SETTLE,        /* ② 已成立，等冲击振荡衰减 */
    FS_STILL,         /* ③ 静止窗统计中 */
    FS_COOLDOWN       /* 已判出，冷却中 */
} fall_state_e;

static volatile bool g_fall_event = false;
static volatile int  g_fall_state = FS_IDLE;
static bool          g_thread_created = false;

/***************************************************************
* 函数名称: fall_thread
* 说    明: 100Hz 采样 + 三阶段状态机
* 参    数: arg 未使用
* 返 回 值: 无
***************************************************************/
static void fall_thread(void *arg)
{
    fall_state_e st = FS_IDLE;
    UINT32 t_stage = 0;          /* 进入当前阶段的 tick */
    UINT32 t_now = 0;
    UINT32 t_stats = 0;          /* 静止窗统计起点 */
    float min_x = 0.0f, max_x = 0.0f;
    float min_y = 0.0f, max_y = 0.0f;
    float min_z = 0.0f, max_z = 0.0f;

    (void)arg;

    if (mpu6050_is_ready() == 0)
    {
        printf("fall: mpu6050 not ready, detector disabled\n");
        return;
    }

    t_stage = (UINT32)LOS_TickCountGet();

    while (1)
    {
        float ax = 0.0f;
        float ay = 0.0f;
        float az = 0.0f;
        float mag = 0.0f;
        UINT32 elapsed = 0;

        LOS_Msleep(FALL_SAMPLE_MS);

        /* 单次 I2C 读失败不改变状态，下一拍重试 */
        if (mpu6050_read_accel_g(&ax, &ay, &az) != 0)
        {
            continue;
        }

        mag = sqrtf(ax * ax + ay * ay + az * az);
        t_now = (UINT32)LOS_TickCountGet();
        elapsed = t_now - t_stage;

        switch (st)
        {
        case FS_IDLE:
            /* ① 触发点：合加速度掉到接近 0 */
            if (mag < FALL_FREEFALL_G)
            {
                st = FS_FREEFALL;
                t_stage = t_now;
            }
            break;

        case FS_FREEFALL:
            if (mag > FALL_IMPACT_G)
            {
                /* 自由落体后直接撞上，中间没机会回到常重力：
                 * 只要失重段够 100ms，①② 算连续满足 */
                if (elapsed >= FALL_FREEFALL_MS)
                {
                    st = FS_SETTLE;
                    t_stage = t_now;
                }
                else
                {
                    st = FS_IDLE;
                }
            }
            else if (mag >= FALL_FREEFALL_G)
            {
                /* 重力恢复，失重段结束：够时长就等冲击，不够则本轮作废 */
                if (elapsed >= FALL_FREEFALL_MS)
                {
                    st = FS_WAIT_IMPACT;
                    t_stage = t_now;
                }
                else
                {
                    st = FS_IDLE;
                }
            }
            else if (elapsed >= 1000U)
            {
                /* 持续失重超 1s 不合常理（自由落体没那么久），重新开始 */
                st = FS_IDLE;
            }
            break;

        case FS_WAIT_IMPACT:
            if (mag > FALL_IMPACT_G)
            {
                st = FS_SETTLE;
                t_stage = t_now;
            }
            else if (elapsed >= FALL_IMPACT_WAIT_MS)
            {
                /* 只有失重没有冲击：比如把设备快速拎起来，不是跌倒 */
                st = FS_IDLE;
            }
            break;

        case FS_SETTLE:
            /* 冲击后的振荡衰减期不参与判定，避免把冲击尾巴当成"在动" */
            if (elapsed >= FALL_SETTLE_MS)
            {
                st = FS_STILL;
                t_stage = t_now;
                t_stats = t_now;
                min_x = ax;  max_x = ax;
                min_y = ay;  max_y = ay;
                min_z = az;  max_z = az;
            }
            break;

        case FS_STILL:
            /* 合模值回到常重力区间才叫"躺着不动"；还在翻滚/翻滚式弹跳则撤销 */
            if ((mag < FALL_STILL_MAG_MIN) || (mag > FALL_STILL_MAG_MAX))
            {
                st = FS_IDLE;
                break;
            }

            if (ax < min_x) { min_x = ax; }
            if (ax > max_x) { max_x = ax; }
            if (ay < min_y) { min_y = ay; }
            if (ay > max_y) { max_y = ay; }
            if (az < min_z) { min_z = az; }
            if (az > max_z) { max_z = az; }

            /* 窗内任一轴极差过大 → 人爬起来了 / 设备被捡起，立刻撤销 */
            if (((max_x - min_x) > FALL_STILL_AXIS_G) ||
                ((max_y - min_y) > FALL_STILL_AXIS_G) ||
                ((max_z - min_z) > FALL_STILL_AXIS_G))
            {
                st = FS_IDLE;
                break;
            }

            if ((t_now - t_stats) >= FALL_STILL_MS)
            {
                /* 三阶段全部成立。只置事件，不声光、不上云。 */
                g_fall_event = true;
                printf("fall: DETECTED 3-phase, axis delta x=%d y=%d z=%d (g*100)\n",
                       (int)((max_x - min_x) * 100.0f),
                       (int)((max_y - min_y) * 100.0f),
                       (int)((max_z - min_z) * 100.0f));
                st = FS_COOLDOWN;
                t_stage = t_now;
            }
            break;

        case FS_COOLDOWN:
            if (elapsed >= FALL_COOLDOWN_MS)
            {
                st = FS_IDLE;
            }
            break;

        default:
            st = FS_IDLE;
            t_stage = t_now;
            break;
        }

        g_fall_state = (int)st;
    }
}

/***************************************************************
* 函数名称: fall_detect_init
* 说    明: 创建跌倒判定线程
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void fall_detect_init(void)
{
    unsigned int thread_id = 0;
    TSK_INIT_PARAM_S task = {0};
    unsigned int ret = LOS_OK;

    if (g_thread_created)
    {
        return;
    }

    task.pfnTaskEntry = (TSK_ENTRY_FUNC)fall_thread;
    task.uwStackSize = FALL_TASK_STACK;
    task.pcName = "fall detect";
    task.usTaskPrio = FALL_TASK_PRIO;

    ret = LOS_TaskCreate(&thread_id, &task);
    if (ret != LOS_OK)
    {
        printf("fall: create task failed ret=0x%x\n", ret);
        return;
    }

    g_thread_created = true;
    printf("fall: detector started%s (100Hz, freefall<%d impact>%d still %dms)\n",
           FALL_DEMO_MODE ? " [DEMO]" : "",
           (int)(FALL_FREEFALL_G * 100.0f), (int)(FALL_IMPACT_G * 100.0f), FALL_STILL_MS);
}

/***************************************************************
* 函数名称: fall_take_event
* 说    明: 取走一次跌倒事件（读到即清），供主线程轮询
* 参    数: 无
* 返 回 值: true 表示发生过一次三阶段成立
***************************************************************/
bool fall_take_event(void)
{
    if (g_fall_event == false)
    {
        return false;
    }

    g_fall_event = false;
    return true;
}

/***************************************************************
* 函数名称: fall_is_busy
* 说    明: 是否正在判定过程中
* 参    数: 无
* 返 回 值: true 表示处于 失重/等冲击/衰减/静止 任一阶段
***************************************************************/
bool fall_is_busy(void)
{
    int s = g_fall_state;

    return (s == FS_FREEFALL) || (s == FS_WAIT_IMPACT) ||
           (s == FS_SETTLE) || (s == FS_STILL);
}
