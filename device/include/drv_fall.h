#ifndef __DRV_FALL_H__
#define __DRV_FALL_H__

#include <stdbool.h>

/*
 * FR-2.5 跌倒判定：失重 → 冲击 → 冲击后静止，三阶段必须按时间顺序连续发生。
 * 全部在开发板本地完成（需求文档 §9「本地优先判定」），不依赖云端。
 *
 * 语义边界（需求文档 §2.4）：MPU6050 固定在开发板上时，测到的是开发板自身
 * 被撞倒/被摔落/被移位，不等价于老人本体跌倒，答辩须讲明。
 */

/* ================== 演示模式开关 ==================
 * 1 = 演示值：阈值放宽，轻轻一晃 / 从 10cm 松手就能触发，方便现场反复演示
 * 0 = 真实值：按跌倒的物理特征取值，需按 FR-2.5 用四类样本标定后微调
 *     （正常行走 / 快速坐下 / 模拟跌倒 / 物品坠落，各 20 组）
 *
 * ⚠️ 答辩与文档里不要把演示值当真实值写（需求文档 §7 要求两档分别标注）。
 * ⚠️ 演示值放宽后，日常搬动设备（托起→放下）也可能凑出「失重+冲击+静止」，
 *    这是放宽阈值的必然代价，演示结束务必改回 0。 */
#define FALL_DEMO_MODE           1

#if FALL_DEMO_MODE

/* ---- 演示值：易触发 ---- */
#define FALL_FREEFALL_G          0.55f    /* ① 低于此值算失重（真实 0.40） */
#define FALL_FREEFALL_MS         60       /* ① 持续时长（真实 100） */
#define FALL_IMPACT_G            1.80f    /* ② 高于此值算冲击（真实 2.50） */
#define FALL_IMPACT_WAIT_MS      800      /* ①→② 最长间隔 */
#define FALL_SETTLE_MS           400      /* ②→③ 振荡衰减期（真实 500） */
#define FALL_STILL_MS            1500     /* ③ 静止保持（真实 3000，演示不用等太久） */
#define FALL_STILL_AXIS_G        0.45f    /* ③ 单轴极差上限（真实 0.30，手抖也不撤销） */
#define FALL_STILL_MAG_MIN       0.30f    /* ③ 合模值下限（真实 0.50） */
#define FALL_STILL_MAG_MAX       1.80f    /* ③ 合模值上限（真实 1.50） */
#define FALL_COOLDOWN_MS         15000    /* 判出后冷却（真实 60000，15s 可再演一次） */

#else

/* ---- 真实值：按 FR-2.5 物理特征，需实机标定 ---- */
#define FALL_FREEFALL_G          0.40f    /* ① 失重：合加速度掉到接近 0 */
#define FALL_FREEFALL_MS         100      /* ① 失重要持续这么久才算数 */
#define FALL_IMPACT_G            2.50f    /* ② 冲击：落地瞬间的高幅峰值 */
#define FALL_IMPACT_WAIT_MS      800      /* ①→② 最长间隔，超时本轮作废 */
#define FALL_SETTLE_MS           500      /* ②→③ 冲击后等振荡衰减 */
#define FALL_STILL_MS            3000     /* ③ 衰减后要静止这么久，合计约 3.5s */
#define FALL_STILL_AXIS_G        0.30f    /* ③ 窗内单轴极差上限，超了说明在动 */
#define FALL_STILL_MAG_MIN       0.50f    /* ③ 窗内合模值下限（排除继续翻滚） */
#define FALL_STILL_MAG_MAX       1.50f    /* ③ 窗内合模值上限 */
#define FALL_COOLDOWN_MS         60000    /* 判出后冷却，避免同一次跌倒反复上报 */

#endif /* FALL_DEMO_MODE */

/* 启动判定线程（内部会检查 MPU6050 是否就绪，未就绪则线程直接退出）。
 * 必须在 mpu6050_dev_init() 成功之后调用。 */
void fall_detect_init(void);

/* 取走一次「三阶段成立」事件：返回 true 表示自上次调用以来发生了一次跌倒判定。
 * 只置标志；声光与上云由主线程处置（见 iot_smart_home_example.c）。 */
bool fall_take_event(void);

/* 当前是否正在判定过程中（调试用） */
bool fall_is_busy(void);

#endif /* __DRV_FALL_H__ */
