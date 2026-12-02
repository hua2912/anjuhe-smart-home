/*
 * 告警事件队列 —— 断网补报用
 *
 * 背景：华为云 IoTDA 不缓存设备上行数据（离线缓存只覆盖「平台→设备」方向），
 * 设备断网期间产生的告警平台根本收不到，重连后也不会索要。
 * 所以必须设备端自己存、自己补。
 *
 * 工作方式：事件【总是入队】，发送成功才出队。
 *   在线  → 入队后下一拍就发掉，队列基本常空
 *   断网  → 堆在队列里，重连且校时成功后逐条补发
 * 比「只在断网时入队」更可靠：后者会漏掉「连接看着正常但 publish 失败」的那一拍。
 *
 * 通道：用事件上报（sys/events/up）而不是属性上报。
 * 属性上报平台按【接收时间】记，补 N 条会让历史曲线全堆在补报那一刻；
 * 事件上报自带 event_time，平台按它记录，时间才是对的。
 *
 * 存储：纯 RAM，掉电即丢（方案 A）。要跨断电保留需再落 Flash（方案 B）。
 * 32 条 × 8 字节 = 256 字节，对 7MB heap 可忽略。
 */

#ifndef __ALARM_QUEUE_H__
#define __ALARM_QUEUE_H__

#include <stdbool.h>
#include <stdint.h>

/* 事件类型，与 iot.c 里的 alarmType 字符串一一对应 */
#define EVT_TYPE_FALL   1   /* 三阶段跌倒判定 */
#define EVT_TYPE_K3     2   /* K3 手动求助 */
#define EVT_TYPE_ENV    3   /* 温湿度/可燃气超阈值 */

/* 「环境异常」到底是哪一项超了。
 *
 * 以前只上报 alarmType=env，固件内部明明算出了三个布尔值却没带出去，
 * 云端只能拿设备影子去猜 —— 而属性上报 10 秒一次，峰值常落在两次上报之间，
 * 猜不准就退化成笼统的「环境异常」（实测出现过固件报 env、云端读到 gas 已回落）。
 * 现在随事件一起上报，服务端/App 零猜测，能直接显示「温度异常 / 湿度异常 / 可燃气异常」。
 */
#define EVT_CAUSE_NONE  0
#define EVT_CAUSE_GAS   1   /* 可燃气（MQ-2 广谱，烟雾与可燃气分不开） */
#define EVT_CAUSE_TEMP  2   /* 温度双端：过高 / 过低 */
#define EVT_CAUSE_HUMI  3   /* 湿度偏高 */

/* 队列深度。跌倒/求助永不覆盖，环境异常可被挤掉。 */
#define ALARM_Q_SIZE    32

/* 同一路告警的去抖窗口。湿度在阈值附近抖动时，
 * 每拍都可能翻一次 ON/OFF，不去抖会把队列和 MQTT 都刷爆。 */
#define EVT_DEBOUNCE_MS 5000

typedef struct
{
    uint8_t  type;      /* EVT_TYPE_* */
    uint8_t  state;     /* 1 = 告警开始，0 = 解除 */
    uint8_t  cause;     /* EVT_CAUSE_*，仅 EVT_TYPE_ENV 有意义；其余填 EVT_CAUSE_NONE */
    uint16_t seq;       /* 全局递增序号，服务端按 deviceId + seq 去重 */
    uint32_t tick;      /* 事件发生时刻，LOS_TickCountGet()，1 tick = 1ms */
} alarm_evt_t;

void alarm_q_init(void);

/*
 * 入队一条事件。内部做去抖与队满淘汰，调用方不用管。
 * cause 用 EVT_CAUSE_*；跌倒/求助一律传 EVT_CAUSE_NONE。
 */
void alarm_q_push(uint8_t type, uint8_t state, uint8_t cause);

int  alarm_q_count(void);       /* 当前待发条数 */
int  alarm_q_dropped(void);     /* 因队满且无可淘汰项而丢弃的总数（诊断用） */

bool alarm_q_peek(alarm_evt_t *out);   /* 取队首，不出队 */
void alarm_q_pop(void);                /* 出队（发送成功后调用） */

/*
 * 把事件发生时刻换算成华为云 event_time 格式 "yyyyMMddTHHmmssZ"（UTC）。
 * 原理：当前绝对时间 - (now_tick - evt_tick)，即「现在往前推多久」。
 *   - 断网但没断电：tick 连续，能算出准确的绝对时间
 *   - 断网又断电  ：tick 归零、队列也在 RAM 里一起没了，不会算出错误时间
 * 返回：0 成功；-1 表示还没校时（调用方应不带 event_time 字段上报，
 *       让平台用接收时间兜底，别给一个错的绝对时间）。
 */
int alarm_q_event_time(uint32_t evt_tick, char *buf, int len);

#endif /* __ALARM_QUEUE_H__ */
