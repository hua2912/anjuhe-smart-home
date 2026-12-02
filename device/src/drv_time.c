/*
 * Copyright (c) 2026 安居鹤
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
 *
 * 板载 NTP 校时（给老人首页右下角显示 年-月-日 时:分 提供时间）
 * ------------------------------------------------------------------------
 * 为什么自己写，而不用 lwIP 自带的 SNTP：
 *   third_party/lwip 里确实有 apps/sntp/sntp.c，但 kernel 的 lwip-2.1 组件
 *   没把它编进固件，lwipopts.h 里 LWIP_SNTP 也是关的（默认 0）。要用它就得：
 *     ① 往本模块 sources 加 sntp.c 并 -D LWIP_SNTP=1
 *     ② 去改全板共用的 lwipopts.h 覆盖 SNTP_SET_SYSTEM_TIME 宏
 *        （该宏默认就是个空实现 UNUSED_ARG，不覆盖等于白校时）
 *   而 NTP 协议本身极简：UDP 123，请求 48 字节（首字节 0x23 = VN4 + 客户端模式3），
 *   回包偏移 40 处那 4 字节即 transmit timestamp，减 2208988800 得到 UNIX 秒。
 *   所以这里直接用 lwIP 的 raw UDP 写一个最小实现，一份公共配置都不动。
 *
 * ⚠️ 硬件前提：RK2206 这块板【没有掉电保持的 RTC】（整套 SDK 里没有可用 RTC 驱动），
 *    每次上电都必须联网重新校时；在校时成功前 drv_time_valid() 返回 0，
 *    UI 不显示时间，以免出现 1970-01-01 误导老人。
 */

#include <stdio.h>
#include <string.h>

#include "los_task.h"
#include "los_tick.h"
#include "config_network.h"
#include "lwip/udp.h"
#include "lwip/pbuf.h"
#include "lwip/inet.h"

#include "drv_time.h"

#define TIME_TASK_STACK     4096
#define TIME_TASK_PRIO      25

/* 阿里公共授时服务；走 IP 而不是域名，省掉一层 DNS 依赖 */
#define NTP_SERVER_IP       "203.107.6.88"
#define NTP_PORT            123

#define TIME_RETRY_MS       10000      /* 失败/还没网：10s 后再试 */
#define TIME_RESYNC_MS      3600000    /* 成功后每 1 小时校准一次 */
#define TIME_REPLY_WAIT_MS  3000       /* 等回包最多 3s */

/* 1900-01-01（NTP 纪元）到 1970-01-01（UNIX 纪元）之间的秒数 */
#define EPOCH_1900_TO_1970  2208988800UL
/* 低于这个值的都当成脏数据：对应 2023-11-14，用来挡掉 0 和从 1900 起算的回包 */
#define MIN_VALID_UNIX      1700000000UL

#define SEC_PER_DAY         86400UL
#define SEC_PER_HOUR        3600UL

/* 北京时间 = UTC + 8 小时（中国不实行夏令时，不需要 DST 处理） */
#define BEIJING_OFFSET_SEC  (8 * SEC_PER_HOUR)

static const unsigned char g_month_days[12] =
    {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};

static struct udp_pcb *g_ntp_pcb = NULL;
static volatile unsigned long g_rx_sec = 0;   /* 回调里收到的 NTP 秒（原始） */

static unsigned long g_base_unix = 0;         /* 校时那一刻的 UNIX 秒 */
static unsigned long g_base_ms   = 0;         /* 校时那一刻的系统毫秒 */
static volatile int  g_valid     = 0;         /* 是否已校时成功 */


static unsigned long sys_now_ms(void)
{
    /* 用 tick * 每 tick 毫秒 换算，避开 LOS_Tick2Ms 是否导出的问题 */
    return (unsigned long)((unsigned long)LOS_TickCountGet() * OS_MS_PER_TICK);
}

static int is_leap_year(int y)
{
    return (((y % 4) == 0) && ((y % 100) != 0)) || ((y % 400) == 0);
}

/* UNIX 秒 -> 日历。自己算，不依赖 musl 的 gmtime/localtime：
 * 少一层 libc 依赖，也不用管 TZ 环境变量。 */
static void unix_to_calendar(unsigned long unix_sec, int *year, int *mon, int *day,
                             int *hour, int *min, int *sec)
{
    unsigned long days = unix_sec / SEC_PER_DAY;
    unsigned long rest = unix_sec % SEC_PER_DAY;
    int y = 1970;
    int m = 0;

    if (hour != NULL) *hour = (int)(rest / SEC_PER_HOUR);
    rest = rest % SEC_PER_HOUR;
    if (min != NULL) *min = (int)(rest / 60);
    rest = rest % 60;
    if (sec != NULL) *sec = (int)rest;

    while (1)
    {
        unsigned long ylen = is_leap_year(y) ? 366UL : 365UL;
        if (days < ylen)
        {
            break;
        }
        days -= ylen;
        y++;
    }

    for (m = 0; m < 12; m++)
    {
        unsigned long mlen = g_month_days[m];
        if ((m == 1) && is_leap_year(y))
        {
            mlen = 29UL;
        }
        if (days < mlen)
        {
            break;
        }
        days -= mlen;
    }

    if (year != NULL) *year = y;
    if (mon  != NULL) *mon  = m + 1;
    if (day  != NULL) *day  = (int)days + 1;
}


/***************************************************************
 * 函数名称: ntp_recv_cb
 * 说    明: lwIP 收到 NTP 回包后在这里取 transmit timestamp。
 *           跑在 lwIP 的 TCPIP 线程里，只写一个 volatile 变量，
 *           不去动别的全局状态，避免和校时线程抢数据。
 ***************************************************************/
static void ntp_recv_cb(void *arg, struct udp_pcb *pcb, struct pbuf *p,
                        const ip_addr_t *addr, u16_t port)
{
    (void)arg;
    (void)pcb;
    (void)addr;
    (void)port;

    if (p == NULL)
    {
        return;
    }

    /* NTP 包头 48 字节，transmit timestamp 在第 40~43 字节 */
    if (p->len >= 44)
    {
        unsigned char *d = (unsigned char *)p->payload;
        g_rx_sec = ((unsigned long)d[40] << 24) |
                   ((unsigned long)d[41] << 16) |
                   ((unsigned long)d[42] << 8)  |
                   ((unsigned long)d[43]);
    }

    pbuf_free(p);
}


/***************************************************************
 * 函数名称: ntp_sync_once
 * 说    明: 发起一次 NTP 请求并等待回包，成功后更新本地时基。
 * 返 回 值: 0 成功，非 0 失败（没回包 / 回包无效 / 建 socket 失败）
 ***************************************************************/
static int ntp_sync_once(void)
{
    struct pbuf *q = NULL;
    ip_addr_t srv;
    int waited = 0;
    unsigned long unix_sec = 0;

    if (g_ntp_pcb == NULL)
    {
        g_ntp_pcb = udp_new();
        if (g_ntp_pcb == NULL)
        {
            return -1;
        }
        udp_recv(g_ntp_pcb, ntp_recv_cb, NULL);
    }

    if (ipaddr_aton(NTP_SERVER_IP, &srv) == 0)
    {
        return -1;
    }

    q = pbuf_alloc(PBUF_TRANSPORT, 48, PBUF_RAM);
    if (q == NULL)
    {
        return -1;
    }
    memset(q->payload, 0, 48);
    /* LI=0(无预告) VN=4(版本号) Mode=3(客户端) -> 0x23 */
    ((unsigned char *)q->payload)[0] = 0x23;

    g_rx_sec = 0;
    if (udp_sendto(g_ntp_pcb, q, &srv, NTP_PORT) != ERR_OK)
    {
        pbuf_free(q);
        return -1;
    }
    pbuf_free(q);

    /* 轮询等回包：lwIP 回调没法直接通知到本线程，轮询最简单也够用 */
    while (waited < TIME_REPLY_WAIT_MS)
    {
        if (g_rx_sec != 0)
        {
            break;
        }
        LOS_Msleep(100);
        waited += 100;
    }

    if (g_rx_sec == 0)
    {
        return -1;   /* 超时没回包：UDP 123 可能被网络挡了 */
    }

    if (g_rx_sec < EPOCH_1900_TO_1970)
    {
        g_rx_sec = 0;
        return -1;   /* 脏数据 */
    }

    unix_sec = g_rx_sec - EPOCH_1900_TO_1970;
    g_rx_sec = 0;

    if (unix_sec < MIN_VALID_UNIX)
    {
        return -1;   /* 时间戳明显不对（1900 起点或 0），丢掉 */
    }

    /* 记下这一秒，之后用系统 tick 推进，不用反复问服务器 */
    g_base_unix = unix_sec;
    g_base_ms   = sys_now_ms();
    g_valid     = 1;
    return 0;
}


/***************************************************************
 * 函数名称: drv_time_thread
 * 说    明: 后台校时线程。连上路由器拿到 IP 后才发请求；
 *           失败 10s 重试，成功后每小时校准一次纠正 tick 漂移。
 ***************************************************************/
static void drv_time_thread(void *arg)
{
    WifiLinkedInfo info;

    (void)arg;

    /* 让 WiFi/DHCP 先起来，别在拿到 IP 之前就去查链路 */
    LOS_Msleep(5000);

    while (1)
    {
        memset(&info, 0, sizeof(info));

        /* 同 cfg_service_thread 的判法：连上且已分配到 IP 才有资格校时 */
        if (GetLinkedInfo(&info) == WIFI_SUCCESS &&
            info.connState == WIFI_CONNECTED &&
            info.ipAddress != 0)
        {
            if (ntp_sync_once() == 0)
            {
                int y, mo, d, h, mi;
                drv_time_get(&y, &mo, &d, &h, &mi, NULL);
                printf("drv_time: sync ok %d-%d-%d %d:%d\n", y, mo, d, h, mi);
                LOS_Msleep(TIME_RESYNC_MS);
                continue;
            }
        }

        LOS_Msleep(TIME_RETRY_MS);
    }
}


/***************************************************************
 * 函数名称: drv_time_start
 * 说    明: 创建校时线程（在系统初始化时调用一次）
 ***************************************************************/
void drv_time_start(void)
{
    unsigned int tid = 0;
    unsigned int ret;
    TSK_INIT_PARAM_S task = {0};

    task.pfnTaskEntry = (TSK_ENTRY_FUNC)drv_time_thread;
    task.uwStackSize  = TIME_TASK_STACK;
    task.pcName       = "time sync";
    task.usTaskPrio   = TIME_TASK_PRIO;

    ret = LOS_TaskCreate(&tid, &task);
    if (ret != LOS_OK)
    {
        printf("drv_time: create task failed 0x%x\n", ret);
    }
}


/***************************************************************
 * 函数名称: drv_time_valid
 * 说    明: 是否已完成过至少一次校时。UI 拿到 0 就不要显示时间。
 ***************************************************************/
int drv_time_valid(void)
{
    return g_valid;
}


/***************************************************************
 * 函数名称: drv_time_get
 * 说    明: 取当前北京时间。未校时成功时全部填 0，交给调用方判断。
 ***************************************************************/
void drv_time_get(int *year, int *mon, int *day, int *hour, int *min, int *sec)
{
    unsigned long utc;

    if (year != NULL) *year = 0;
    if (mon  != NULL) *mon  = 0;
    if (day  != NULL) *day  = 0;
    if (hour != NULL) *hour = 0;
    if (min  != NULL) *min  = 0;
    if (sec  != NULL) *sec  = 0;

    if (g_valid == 0)
    {
        return;
    }

    utc = g_base_unix + (unsigned long)((sys_now_ms() - g_base_ms) / 1000UL);
    unix_to_calendar(utc + BEIJING_OFFSET_SEC, year, mon, day, hour, min, sec);
}
