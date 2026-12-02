/*
 * 告警事件队列实现 —— 详见 alarm_queue.h 的设计说明
 *
 * 存储布局（flash 自定义区，共 32 个 64B 槽，CUSTOM+0..+31）：
 *   CUSTOM+5         seq 记录（magic + uint32 seq + 校验）
 *   CUSTOM+6/+31     队列头 A/B 两份（magic + gen + head + count + 校验），交替写
 *   CUSTOM+7..+30    24 个记录槽，每槽 7 条 × 8 字节 = 56 字节
 *
 * 每条记录 8 字节：
 *   b0      = 0x80 | type(2b) | state(1b)<<2 | cause(2b)<<3
 *   b1..b3  = seq（24 位小端）
 *   b4..b7  = epoch（Unix 秒，小端；0 表示入队时没校时）
 */

#include "alarm_queue.h"
#include "drv_time.h"
#include "los_tick.h"
#include "config_network.h"
#include "lz_hardware/flash.h"
#include "lz_hardware/vendor.h"
#include "lz_hardware/errno.h"

#include <stdio.h>
#include <string.h>

/* ---------------- flash 布局 ---------------- */

#define FLASH_ID_SEQ      ((VendorID)(VENDOR_ID_CUSTOM + 5))
#define FLASH_ID_HDR_A    ((VendorID)(VENDOR_ID_CUSTOM + 6))
#define FLASH_ID_HDR_B    ((VendorID)(VENDOR_ID_CUSTOM + 31))
#define FLASH_SLOT_BASE   (VENDOR_ID_CUSTOM + 7)

#define FLASH_SLOT_NUM    24
#define REC_PER_SLOT      7
#define REC_BYTES         8
#define SLOT_BYTES        (REC_PER_SLOT * REC_BYTES)     /* 56，< 64 */
#define QCAP              (FLASH_SLOT_NUM * REC_PER_SLOT) /* 168 */

/* 容量改了却忘了改槽数时，编译期直接报错，别等到现场丢事件 */
typedef char alarm_q_capacity_check[(QCAP == ALARM_Q_SIZE) ? 1 : -1];

#define HDR_MAGIC0 'A'
#define HDR_MAGIC1 'J'
#define HDR_MAGIC2 'Q'
#define HDR_MAGIC3 'H'

#define SEQ_MAGIC0 'A'
#define SEQ_MAGIC1 'J'
#define SEQ_MAGIC2 'S'
#define SEQ_MAGIC3 'Q'

/* 2100-01-01，超过说明这条记录是空白 flash（0xFF）读出来的垃圾 */
#define EPOCH_SANE_MAX 4102444800u

/* ---------------- 队列状态 ---------------- */

static alarm_evt_t s_q[ALARM_Q_SIZE];
static int         s_count   = 0;
static int         s_dropped = 0;
static uint16_t    s_head    = 0;       /* 队首在 flash 环形空间里的下标 */
static uint32_t    s_seq     = 0;
static uint32_t    s_gen     = 0;       /* 队列头代数：A/B 双份交替写，取新的那份 */
static VendorID    s_hdr_next = FLASH_ID_HDR_A;  /* 下一次头写哪一份 */

/* 去抖状态：按 EVT_TYPE_* - 1 索引 */
static bool     s_seen[3]      = {false, false, false};
static uint32_t s_last_tick[3] = {0, 0, 0};

/* ---------------- 小工具 ---------------- */

static void put_u32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)(v & 0xFF);
    p[1] = (unsigned char)((v >> 8) & 0xFF);
    p[2] = (unsigned char)((v >> 16) & 0xFF);
    p[3] = (unsigned char)((v >> 24) & 0xFF);
}

static uint32_t get_u32(const unsigned char *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t hdr_check(uint16_t head, uint16_t count, uint32_t gen)
{
    return 0x9E3779B9u ^ ((uint32_t)head << 16) ^ (uint32_t)count
           ^ (gen * 2654435761u);
}

/* (y, m, d) -> 距 1970-01-01 的天数（Howard Hinnant 算法） */
static long days_from_civil(int y, int m, int d)
{
    int era;
    int yoe;
    int doy;
    int doe;

    y -= (m <= 2) ? 1 : 0;
    era = ((y >= 0) ? y : (y - 399)) / 400;
    yoe = y - era * 400;
    doy = (153 * (m + ((m > 2) ? -3 : 9)) + 2) / 5 + d - 1;
    doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;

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
    doe = (int)(z - era * 146097L);
    yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    yy  = yoe + (int)(era * 400L);
    doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    mp  = (5 * doy + 2) / 153;

    *d = doy - (153 * mp + 2) / 5 + 1;
    *m = mp + ((mp < 10) ? 3 : -9);
    *y = yy + ((*m <= 2) ? 1 : 0);
}

/* 当前 Unix 秒（UTC）；没校时返回 0 */
static uint32_t now_epoch(void)
{
    int  year = 0, mon = 0, day = 0, hour = 0, min = 0, sec = 0;
    long epoch;

    if (drv_time_valid() == 0)
    {
        return 0;
    }

    drv_time_get(&year, &mon, &day, &hour, &min, &sec);
    epoch = days_from_civil(year, mon, day) * 86400L
          + (long)hour * 3600L + (long)min * 60L + (long)sec;
    epoch -= 8L * 3600L;   /* drv_time_get 返回北京时间 */

    return (epoch > 0) ? (uint32_t)epoch : 0;
}

/* ---------------- 记录编解码 ---------------- */

static void rec_pack(const alarm_evt_t *e, unsigned char *b)
{
    b[0] = (unsigned char)(0x80 | (e->type & 0x03) |
                           ((e->state & 0x01) << 2) |
                           ((e->cause & 0x03) << 3));
    b[1] = (unsigned char)(e->seq & 0xFF);
    b[2] = (unsigned char)((e->seq >> 8) & 0xFF);
    b[3] = (unsigned char)((e->seq >> 16) & 0xFF);
    put_u32(b + 4, e->epoch);
}

static int rec_unpack(alarm_evt_t *e, const unsigned char *b)
{
    uint8_t type;
    uint32_t seq;
    uint32_t epoch;

    if ((b[0] & 0x80) == 0)
    {
        return 0;
    }

    type = (uint8_t)(b[0] & 0x03);
    if ((type < EVT_TYPE_FALL) || (type > EVT_TYPE_ENV))
    {
        return 0;
    }

    seq = (uint32_t)b[1] | ((uint32_t)b[2] << 8) | ((uint32_t)b[3] << 16);
    if ((seq == 0) || (seq > ALARM_SEQ_MAX))
    {
        return 0;   /* 空白 flash 读出来的 0xFFFFFF 也要挡掉 */
    }

    epoch = get_u32(b + 4);
    if (epoch > EPOCH_SANE_MAX)
    {
        return 0;
    }

    e->type   = type;
    e->state  = (uint8_t)((b[0] >> 2) & 0x01);
    e->cause  = (uint8_t)((b[0] >> 3) & 0x03);
    e->origin = 1;          /* 来自 flash：tick 是上一次上电的，不能拿来算时间 */
    e->seq    = seq;
    e->epoch  = epoch;
    e->tick   = 0;

    return 1;
}

/* 记录 idx 所在的槽与槽内偏移 */
static int rec_slot_of(uint16_t idx)
{
    return (int)(idx / REC_PER_SLOT);
}

static int rec_offset_of(uint16_t idx)
{
    return (int)((idx % REC_PER_SLOT) * REC_BYTES);
}

static int rec_load(uint16_t idx, alarm_evt_t *e)
{
    unsigned char slot[SLOT_BYTES];
    int s = rec_slot_of(idx);

    if (s >= FLASH_SLOT_NUM)
    {
        return 0;
    }

    memset(slot, 0, sizeof(slot));
    if (VendorGet((VendorID)(FLASH_SLOT_BASE + s), slot, sizeof(slot)) != LZ_HARDWARE_SUCCESS)
    {
        return 0;
    }

    return rec_unpack(e, slot + rec_offset_of(idx));
}

static void rec_save(uint16_t idx, const alarm_evt_t *e)
{
    unsigned char slot[SLOT_BYTES];
    int s = rec_slot_of(idx);

    if (s >= FLASH_SLOT_NUM)
    {
        return;
    }

    /* 读改写：同槽里还有别的记录，不能整槽清掉 */
    memset(slot, 0, sizeof(slot));
    (void)VendorGet((VendorID)(FLASH_SLOT_BASE + s), slot, sizeof(slot));
    rec_pack(e, slot + rec_offset_of(idx));

    if (VendorSet((VendorID)(FLASH_SLOT_BASE + s), slot, sizeof(slot)) != LZ_HARDWARE_SUCCESS)
    {
        printf("alarm_q: record save failed (slot %d)\n", s);
    }
}

/* ---------------- seq / 头 ---------------- */

static void seq_save(void)
{
    unsigned char b[12];

    b[0] = SEQ_MAGIC0; b[1] = SEQ_MAGIC1; b[2] = SEQ_MAGIC2; b[3] = SEQ_MAGIC3;
    put_u32(b + 4, s_seq);
    put_u32(b + 8, 0x5A5A5A5Au ^ s_seq);

    if (VendorSet(FLASH_ID_SEQ, b, sizeof(b)) != LZ_HARDWARE_SUCCESS)
    {
        printf("alarm_q: seq save failed\n");
    }
}

static void seq_load(void)
{
    unsigned char b[12];
    uint32_t v;

    memset(b, 0, sizeof(b));
    if (VendorGet(FLASH_ID_SEQ, b, sizeof(b)) != LZ_HARDWARE_SUCCESS)
    {
        return;
    }
    if ((b[0] != SEQ_MAGIC0) || (b[1] != SEQ_MAGIC1) ||
        (b[2] != SEQ_MAGIC2) || (b[3] != SEQ_MAGIC3))
    {
        return;
    }

    v = get_u32(b + 4);
    if (get_u32(b + 8) != (0x5A5A5A5Au ^ v))
    {
        printf("alarm_q: seq record corrupted, restart from 0\n");
        return;
    }

    s_seq = (v > ALARM_SEQ_MAX) ? ALARM_SEQ_MAX : v;
}

static void hdr_save(void)
{
    unsigned char b[16];
    VendorID id = s_hdr_next;

    s_gen++;

    b[0] = HDR_MAGIC0; b[1] = HDR_MAGIC1; b[2] = HDR_MAGIC2; b[3] = HDR_MAGIC3;
    put_u32(b + 4, s_gen);
    b[8]  = (unsigned char)(s_head & 0xFF);
    b[9]  = (unsigned char)(s_head >> 8);
    b[10] = (unsigned char)(s_count & 0xFF);
    b[11] = (unsigned char)(s_count >> 8);
    put_u32(b + 12, hdr_check(s_head, (uint16_t)s_count, s_gen));

    if (VendorSet(id, b, sizeof(b)) != LZ_HARDWARE_SUCCESS)
    {
        printf("alarm_q: header save failed\n");
        return;   /* 不切换：下次还写这份，另一份继续保底 */
    }

    /* 写完立刻换槽：下一次写另一份，任何时刻至少有一份完整的头 */
    s_hdr_next = (id == FLASH_ID_HDR_A) ? FLASH_ID_HDR_B : FLASH_ID_HDR_A;
}

/* 解析一份头；合法返回 1 */
static int hdr_parse(const unsigned char *b, uint16_t *head, uint16_t *count,
                     uint32_t *gen)
{
    uint16_t h;
    uint16_t c;
    uint32_t g;

    if ((b[0] != HDR_MAGIC0) || (b[1] != HDR_MAGIC1) ||
        (b[2] != HDR_MAGIC2) || (b[3] != HDR_MAGIC3))
    {
        return 0;
    }

    g = get_u32(b + 4);
    h = (uint16_t)((uint16_t)b[8] | ((uint16_t)b[9] << 8));
    c = (uint16_t)((uint16_t)b[10] | ((uint16_t)b[11] << 8));

    if (get_u32(b + 12) != hdr_check(h, c, g))
    {
        return 0;
    }
    if ((g == 0) || (h >= QCAP) || (c > QCAP))
    {
        return 0;
    }

    *head  = h;
    *count = c;
    *gen   = g;
    return 1;
}

static void hdr_restore(uint16_t head, uint16_t count)
{
    int loaded = 0;
    int i;

    /* 只恢复「从队首开始连续有效」的那一段：掉电可能让最后一条只写了一半 */
    for (i = 0; i < count; i++)
    {
        alarm_evt_t e;

        if (!rec_load((uint16_t)((head + i) % QCAP), &e))
        {
            break;
        }
        s_q[loaded] = e;
        if (e.seq > s_seq)
        {
            s_seq = e.seq;
        }
        loaded++;
    }

    s_count = loaded;
    s_head  = head;
}

static void hdr_load(void)
{
    unsigned char ba[16];
    unsigned char bb[16];
    uint16_t ha = 0, ca = 0, hb = 0, cb = 0;
    uint32_t ga = 0, gb = 0;
    int oka;
    int okb;

    memset(ba, 0, sizeof(ba));
    memset(bb, 0, sizeof(bb));

    oka = (VendorGet(FLASH_ID_HDR_A, ba, sizeof(ba)) == LZ_HARDWARE_SUCCESS)
          && hdr_parse(ba, &ha, &ca, &ga);
    okb = (VendorGet(FLASH_ID_HDR_B, bb, sizeof(bb)) == LZ_HARDWARE_SUCCESS)
          && hdr_parse(bb, &hb, &cb, &gb);

    if (oka && (!okb || (ga >= gb)))
    {
        s_gen = ga;
        s_hdr_next = FLASH_ID_HDR_B;   /* 下一次写另一份 */
        hdr_restore(ha, ca);
    }
    else if (okb)
    {
        s_gen = gb;
        s_hdr_next = FLASH_ID_HDR_A;
        hdr_restore(hb, cb);
    }
    else
    {
        printf("alarm_q: no valid header, start empty\n");
    }
}

/* ---------------- 对外接口 ---------------- */

void alarm_q_init(void)
{
    int i;

    s_count   = 0;
    s_dropped = 0;
    s_head    = 0;
    s_seq     = 0;

    for (i = 0; i < 3; i++)
    {
        s_seen[i]      = false;
        s_last_tick[i] = 0;
    }
    memset(s_q, 0, sizeof(s_q));

    FlashInit();

    seq_load();
    hdr_load();

    printf("alarm_q: ready, pending=%d seq=%u\n", s_count, (unsigned)s_seq);
}

int alarm_q_count(void)
{
    return s_count;
}

int alarm_q_dropped(void)
{
    return s_dropped;
}

/* 删除第 idx 条，后面的前移。队列最多 168 条，memmove 的开销可忽略 */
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
    alarm_evt_t e;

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
    s_seen[idx]    = true;
    s_last_tick[idx] = now;

    if (s_count >= ALARM_Q_SIZE)
    {
        /* 队满：保留已经在队列里的（越早越可能是跌倒/求助），丢新来的。
         * 168 条的容量在演示场景下几乎不会满；真满了说明断网很久，
         * 这时新事件也送不出去，丢掉并计数，恢复后能在日志里看到。 */
        s_dropped++;
        printf("evt: queue full, drop type=%d (total dropped %d)\n",
               type, s_dropped);
        return;
    }

    e.type   = type;
    e.state  = state;
    e.cause  = cause;
    e.origin = 0;
    e.tick   = now;
    e.epoch  = now_epoch();      /* 入队时就把绝对时间钉住，补报/跨重启都不漂 */

    s_seq++;
    if (s_seq > ALARM_SEQ_MAX)
    {
        s_seq = 1;               /* 24 位回绕；服务端撞号会重新编号 */
    }
    e.seq = s_seq;

    /* 写盘顺序：记录 → 头 → seq。
     * 掉电在 ①之后②之前：记录成了孤儿，下次入队会被覆盖，队列不变；
     * 掉电在 ②之后③之前：seq 回退，服务端按 (type, triggered_at) 判重后会重新编号。 */
    rec_save((uint16_t)((s_head + s_count) % QCAP), &e);
    s_q[s_count] = e;
    s_count++;
    hdr_save();
    seq_save();

    printf("evt: queued type=%d state=%d cause=%d seq=%u (pending %d)\n",
           type, state, cause, (unsigned)e.seq, s_count);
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
    if (s_count <= 0)
    {
        return;
    }

    remove_at(0);
    s_head = (uint16_t)((s_head + 1) % QCAP);
    hdr_save();
}

int alarm_q_event_time(const alarm_evt_t *evt, char *buf, int len)
{
    int  year, mon, day;
    long epoch;
    long sod;
    uint32_t now_tick;
    uint32_t age_s;

    if ((evt == NULL) || (buf == NULL) || (len < 17))
    {
        return -1;
    }
    buf[0] = 0;

    if (evt->epoch > 0)
    {
        /* 入队时已经校过时：直接用钉住的绝对时间，跨重启也准 */
        epoch = (long)evt->epoch;
        civil_from_days(epoch / 86400L, &year, &mon, &day);
        sod = epoch % 86400L;
    }
    else if ((evt->origin == 0) && (drv_time_valid() != 0))
    {
        uint32_t now_ep;

        /* 本次上电内产生、入队时还没校时，但发送前校上了：用 tick 差值倒推。
         * 只有「本次上电」的事件才能这么算 —— 从 flash 恢复的旧事件 tick 是
         * 上一次上电的，减出来会是几十天前的错误时间。 */
        now_ep = now_epoch();
        if (now_ep == 0)
        {
            return -1;
        }
        epoch = (long)now_ep;
        now_tick = (uint32_t)LOS_TickCountGet();
        age_s = (uint32_t)((now_tick - evt->tick) / 1000u);
        epoch -= (long)age_s;

        if (epoch < 0)
        {
            return -1;
        }
        civil_from_days(epoch / 86400L, &year, &mon, &day);
        sod = epoch % 86400L;
    }
    else
    {
        /* 没校时（或旧事件当时没校时）：让平台用接收时间兜底，别填错时间 */
        return -1;
    }

    if (sod < 0)
    {
        sod += 86400L;
    }

    sprintf(buf, "%04d%02d%02dT%02d%02d%02dZ",
            year, mon, day,
            (int)(sod / 3600L), (int)((sod % 3600L) / 60L), (int)(sod % 60L));

    return 0;
}
