/*
 * 告警事件队列实现 —— 详见 alarm_queue.h 的设计说明
 */

#include "alarm_queue.h"
#include "drv_time.h"
#include "los_tick.h"

#include <stdio.h>
#include <string.h>

static alarm_evt_t s_q[ALARM_Q_SIZE];
static int         s_count   = 0;
static uint16_t    s_seq     = 0;
static int         s_dropped = 0;

/* 去抖状态：按 EVT_TYPE_* - 1 索引 */
static bool     s_seen[3]      = {false, false, false};
static uint32_t s_last_tick[3] = {0, 0, 0};

void alarm_q_init(void)
{
    int i;

    s_count = 0;
    s_seq = 0;
    s_dropped = 0;
    for (i = 0; i < 3; i++)
    {
        s_seen[i] = false;
        s_last_tick[i] = 0;
    }
    memset(s_q, 0, sizeof(s_q));
}

int alarm_q_count(void)
{
    return s_count;
}

int alarm_q_dropped(void)
{
    return s_dropped;
}

/* 删除第 idx 条，后面的前移。队列只有 32 条，memmove 的开销可忽略 */
static void remove_at(int idx)
{
    int i;

    if ((idx < 0) || (idx >= s_count))
    {
        return;
    }

    for (i = idx; i < s_count - 1; i++)
    {
        s_q[i] = s_q[i + 1];
    }
    s_count--;
}

void alarm_q_push(uint8_t type, uint8_t state, uint8_t cause)
{
    uint32_t now;
    int idx;
    int victim;

    if ((type < EVT_TYPE_FALL) || (type > EVT_TYPE_ENV))
    {
        return;
    }

    now = (uint32_t)LOS_TickCountGet();
    idx = type - 1;

    /* 去抖：同一路告警 5 秒内重复翻转直接丢弃。
     * 主要是防湿度/可燃气在阈值附近抖动时把队列和 MQTT 刷爆。 */
    if (s_seen[idx] && ((uint32_t)(now - s_last_tick[idx]) < EVT_DEBOUNCE_MS))
    {
        printf("evt: type=%d debounced (%ums)\n",
               type, (unsigned int)(now - s_last_tick[idx]));
        return;
    }
    s_seen[idx] = true;
    s_last_tick[idx] = now;

    if (s_count >= ALARM_Q_SIZE)
    {
        /* 队满：优先牺牲最旧的环境异常。
         * 跌倒和求助跟人身安全直接相关，宁可丢环境异常也要留住它们。 */
        victim = -1;
        for (int i = 0; i < s_count; i++)
        {
            if (s_q[i].type == EVT_TYPE_ENV)
            {
                victim = i;
                break;
            }
        }

        if (victim < 0)
        {
            s_dropped++;
            printf("evt: queue full, drop type=%d (total dropped %d)\n",
                   type, s_dropped);
            return;
        }

        remove_at(victim);
        printf("evt: queue full, evicted oldest ENV event\n");
    }

    s_q[s_count].type  = type;
    s_q[s_count].state = state;
    s_q[s_count].cause = cause;
    s_q[s_count].tick  = now;
    s_q[s_count].seq   = ++s_seq;
    s_count++;

    printf("evt: queued type=%d state=%d cause=%d seq=%d (pending %d)\n",
           type, state, cause, (int)s_seq, s_count);
}

bool alarm_q_peek(alarm_evt_t *out)
{
    if ((s_count <= 0) || (out == NULL))
    {
        return false;
    }

    *out = s_q[0];
    return true;
}

void alarm_q_pop(void)
{
    remove_at(0);
}

/* ------------------------------------------------------------------
 * 日历换算（Howard Hinnant 算法，不依赖 musl 的 gmtime）
 * 板子上没 RTC，时间全靠 NTP 校时后软件计时，所以这里只做纯算术。
 * ------------------------------------------------------------------ */

/* (y, m, d) -> 距 1970-01-01 的天数 */
static long days_from_civil(int y, int m, int d)
{
    int era;
    int yoe;
    int doy;
    int doe;

    y -= (m <= 2) ? 1 : 0;
    era = ((y >= 0) ? y : (y - 399)) / 400;
    yoe = y - era * 400;                                   /* [0, 399] */
    doy = (153 * (m + ((m > 2) ? -3 : 9)) + 2) / 5 + d - 1; /* [0, 365] */
    doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;            /* [0, 146096] */

    return (long)era * 146097L + (long)doe - 719468L;
}

/* 距 1970-01-01 的天数 -> (y, m, d) */
static void civil_from_days(long z, int *y, int *m, int *d)
{
    long era;
    int  doe;
    int  yoe;
    int  doy;
    int  mp;
    int  yy;

    z += 719468L;
    era = ((z >= 0) ? z : (z - 146096L)) / 146097L;
    doe = (int)(z - era * 146097L);                          /* [0, 146096] */
    yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    yy  = yoe + (int)(era * 400L);
    doy = doe - (365 * yoe + yoe / 4 - yoe / 100);           /* [0, 365] */
    mp  = (5 * doy + 2) / 153;                               /* [0, 11] */

    *d = doy - (153 * mp + 2) / 5 + 1;
    *m = mp + ((mp < 10) ? 3 : -9);
    *y = yy + ((*m <= 2) ? 1 : 0);
}

int alarm_q_event_time(uint32_t evt_tick, char *buf, int len)
{
    int      year, mon, day, hour, min, sec;
    long     epoch;
    long     sod;
    uint32_t now_tick;
    uint32_t age_s;

    if ((buf == NULL) || (len < 17))
    {
        return -1;
    }
    buf[0] = 0;

    /* 没校时就不给绝对时间：宁可让平台用接收时间，也别填一个错的 */
    if (drv_time_valid() == 0)
    {
        return -1;
    }

    drv_time_get(&year, &mon, &day, &hour, &min, &sec);   /* 返回北京时间 */
    epoch = days_from_civil(year, mon, day) * 86400L
          + (long)hour * 3600L + (long)min * 60L + (long)sec;
    epoch -= 8L * 3600L;                                  /* 北京时 → UTC */

    now_tick = (uint32_t)LOS_TickCountGet();
    age_s = (uint32_t)((now_tick - evt_tick) / 1000u);    /* 事件距今多少秒 */
    epoch -= (long)age_s;

    if (epoch < 0)
    {
        return -1;                                        /* 算到 1970 之前，肯定有问题 */
    }

    civil_from_days(epoch / 86400L, &year, &mon, &day);
    sod = epoch % 86400L;
    if (sod < 0)
    {
        sod += 86400L;
    }

    sprintf(buf, "%04d%02d%02dT%02d%02d%02dZ",
            year, mon, day,
            (int)(sod / 3600L), (int)((sod % 3600L) / 60L), (int)(sod % 60L));

    return 0;
}
