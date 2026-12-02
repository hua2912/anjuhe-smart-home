/*
 * 告警事件队列 —— 断网补报 + 掉电保留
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
 * 通道：用设备消息上报（sys/messages/up），由 iot.c 发送。
 * 属性上报平台按【接收时间】记，补 N 条会让历史曲线全堆在补报那一刻；
 * 告警消息自带 eventTime，平台/服务端按它记录，时间才是对的。
 *
 * 存储（方案 B：RAM + Flash 双写）：
 *   - 队列最多 168 条，落在 flash 自定义区（CUSTOM+7 .. CUSTOM+30，24 个 64B 槽，
 *     每槽 7 条 × 8 字节）；
 *   - 队首/条数写在 CUSTOM+6 / CUSTOM+31 两份头里（A/B 交替写，掉电写坏一份还有一份），
 *     seq 写在 CUSTOM+5；
 *   - 入队先写记录、再写头、最后写 seq —— 掉电最多丢最后一条，不会把队列写乱；
 *   - 出队先改 RAM，发成功才写头 —— 掉电会重发一条，服务端按 (deviceId, seq) 去重。
 *
 * seq 必须跨重启递增：服务端 alert_event 上有 UNIQUE(device_id, seq)，
 * 以前 seq 上电从 0 开始，设备一重启就撞历史行，告警被当成重复静默丢掉。
 * 现在 seq 存在 flash（CUSTOM+5），上电接着上次的号继续。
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

/* 队列深度 = 24 个 flash 槽 × 7 条/槽。改这里必须同时改 alarm_queue.c 的
 * FLASH_SLOT_NUM / REC_PER_SLOT（文件里有编译期断言兜底）。 */
#define ALARM_Q_SIZE    168

/* seq 用 24 位存 flash（每条记录 3 字节）。1 千 6 百万条事件，够用几十年；
 * 真到上限就回绕到 1，服务端撞号时会重新编号，不会丢事件。 */
#define ALARM_SEQ_MAX   0xFFFFFFu

/* 同一路告警的去抖窗口。湿度在阈值附近抖动时，
 * 每拍都可能翻一次 ON/OFF，不去抖会把队列和 MQTT 都刷爆。 */
#define EVT_DEBOUNCE_MS 5000

typedef struct
{
    uint8_t  type;      /* EVT_TYPE_* */
    uint8_t  state;     /* 1 = 告警开始，0 = 解除 */
    uint8_t  cause;     /* EVT_CAUSE_*，仅 EVT_TYPE_ENV 有意义；其余填 EVT_CAUSE_NONE */
    uint8_t  origin;    /* 0 = 本次上电产生；1 = 从 flash 恢复（tick 不可跨重启比较） */
    uint32_t seq;       /* 全局递增序号，服务端按 deviceId + seq 去重 */
    uint32_t epoch;     /* 事件发生时的 Unix 秒（UTC）；0 = 当时还没校时 */
    uint32_t tick;      /* 事件发生时刻，LOS_TickCountGet()，1 tick = 1ms */
} alarm_evt_t;

void alarm_q_init(void);

/*
 * 入队一条事件。内部做去抖与队满保护，调用方不用管。
 * cause 用 EVT_CAUSE_*；跌倒/求助一律传 EVT_CAUSE_NONE。
 */
void alarm_q_push(uint8_t type, uint8_t state, uint8_t cause);

int  alarm_q_count(void);       /* 当前待发条数 */
int  alarm_q_dropped(void);     /* 因队满丢弃的总数（诊断用） */

bool alarm_q_peek(alarm_evt_t *out);   /* 取队首，不出队 */
void alarm_q_pop(void);                /* 出队（发送成功后调用） */

/*
 * 把事件发生时刻换算成华为云 eventTime 格式 "yyyyMMddTHHmmssZ"（UTC）。
 *
 *   - 事件入队时已校时 → 直接用当时记下的 epoch，跨重启也准；
 *   - 入队时没校时、但本次上电内后来校上了 → 用 tick 差值倒推；
 *   - 从 flash 恢复的旧事件且当时没校时 → 返回 -1（调用方不带该字段，
 *     让平台用接收时间兜底，别给一个错的绝对时间）。
 *
 * 返回：0 成功；-1 表示没有可靠时间。
 */
int alarm_q_event_time(const alarm_evt_t *evt, char *buf, int len);

#endif /* __ALARM_QUEUE_H__ */
