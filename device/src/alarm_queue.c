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

/**
 * 把一条事件压成 8 字节写进 flash。
 *
 * 为什么要压：一个 64B 的 Vendor 槽要放 7 条记录（7×8=56），
 * 直接存结构体（几十字节）会让容量掉到个位数，断网时一两个小时就满了。
 *
 * 位域分配（b0）：
 *   7     固定 1 —— 空白 flash 是 0xFF，用它区分「有效记录」和「没写过的槽」
 *   0..1  事件类型（最多 4 种）
 *   2     ON/OFF 状态（1 位足够，不用 char）
 *   3..4  触发原因 cause（gas/temp/humi 三选一 + 0）
 */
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

/**
 * 从 flash 字节还原一条事件。合法返回 1，任何一项校验不过返回 0。
 *
 * 这里的三个 return 0 不是防御性编程，而是**真的会踩到**：
 *   - 空白槽读出全 0xFF，b0 的 bit7 是 1、type 是 3、seq 是 0xFFFFFF；
 *   - 掉电时只写了一半的槽，可能 magic 对了但 seq 越界。
 * 任何一个漏判，启动后就会凭空多出一条「几十年前的跌倒」。
 *
 * 另外 origin=1 是刻意标记：tick 是**上一次上电**的计数，
 * 拿它和本次的 LOS_TickCountGet() 相减会得到负数或几天前的错误时间
 * （见 alarm_q_event_time 里的分支判断）。
 */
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

/* 记录 idx 所在的槽号（0..23）与槽内字节偏移（0/8/16/.../48） */
static int rec_slot_of(uint16_t idx)
{
    return (int)(idx / REC_PER_SLOT);
}

static int rec_offset_of(uint16_t idx)
{
    return (int)((idx % REC_PER_SLOT) * REC_BYTES);
}

/**
 * 读第 idx 条记录 = 先读整槽（56B）再按偏移切出 8B。
 *
 * 扇区粒度限制：flash 只能按 Vendor 槽整块读写，没有「读 8 个字节」的接口，
 * 所以每次都要把同槽的另外 6 条一起读上来，这是硬件决定的，不是写懒了。
 */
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

/**
 * 写第 idx 条记录 —— 必须「读整槽 → 改 8 字节 → 写回整槽」。
 *
 * ⚠️ 不能直接把一个 56B 的零缓冲写下去：同一槽里还有另外 6 条有效记录，
 * 整槽写入会把它们抹成空白（表现为：断网期间同一时段的事件莫名少了 6 条）。
 */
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

/**
 * 持久化 seq 计数器。
 *
 * 为什么要单独存一份：seq 是服务端去重的业务键（UNIQUE(device_id, seq)）。
 * 如果只存在 RAM，每次重启都从 1 开始，新告警会和历史上同号的旧告警撞键，
 * 被服务端当成重复直接丢掉 —— 表现就是「设备重启后再也不产生告警」。
 *
 * 校验用「常量 XOR seq」而不是 CRC：这里只需要发现全 0 / 全 FF 这类
 * 明显损坏，一个 32 位异或已经够用，且不引入 CRC 表。
 */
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

/**
 * 启动时恢复 seq。magic 或校验任一不符就当没写过（从 0 开始）。
 *
 * 宁可从 0 重来也不猜一个值：读错了会让 seq 跳到一个很大的数，
 * 之后所有新事件都「看起来比历史新」，服务端排序和判重都会乱。
 */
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

/**
 * 写队列头（head + count），A/B 两份轮流写。
 *
 * 为什么要两份 + 代数 gen，而不是一份加 CRC：
 * flash 写入过程中掉电会留下一个**写坏的槽**。只有一份头时，这一份坏了
 * 整个队列就丢了（168 条事件全没了）。两份交替写保证「任何时刻至少有一份
 * 是上一次完整写成功的」，启动时取 gen 更大且校验通过的那份。
 *
 * gen 每次 +1 而不写入时间戳，是因为 RTC 可能没校时（epoch=0），
 * 单调计数器在任何情况下都可靠。
 */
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

/**
 * 按头里的 head/count 把记录读回 RAM 队列。
 *
 * 只恢复「从队首开始连续有效」的一段，遇到第一条无效就停：
 * 掉电可能让最后一条只写了一半，后面即使还有旧数据也不能要 ——
 * 中间断一条就整段截断，保证队列永远是「连续的一段」，不会出现空洞。
 */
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

/**
 * 启动时选一份可用的头。
 *
 * 三种情况：
 *   - 两份都合法：取 gen 大的（更新的那次写）；
 *   - 只有一份合法：用那份，并把「下次该写哪份」指向对面（补回双份冗余）；
 *   - 都不合法：当空队列启动，并打日志 —— 这是唯一会丢历史事件的情况。
 */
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

/**
 * 队列初始化 —— 必须在任何 alarm_q_* 调用之前执行一次（main 里、上报线程启动前）。
 *
 * 顺序不能换：先 FlashInit 才能 VendorGet，先 seq_load 才能在 hdr_restore
 * 里用「记录里的 seq 大于当前 s_seq 就抬高」修掉「头写成功但 seq 没写成功」
 * 那种半截状态（写盘顺序见 alarm_q_push 的注释）。
 */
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

/** 当前待发条数（主循环用它决定这一拍要不要尝试补报） */
int alarm_q_count(void)
{
    return s_count;
}

/** 因队满被丢弃的累计条数 —— 只做诊断，恢复后打日志用 */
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

/**
 * 入队一条事件（无论当前是否联网 —— 「总是入队、发成功才出队」）。
 *
 * 四道处理，顺序不能换：
 *   ① 类型越界直接丢（防止调用方传错值写坏记录）；
 *   ② 同路告警 5 秒去抖（湿度/燃气在阈值附近抖会把队列刷爆）；
 *   ③ 队满丢新来的并计数（老事件更可能是跌倒/求助）；
 *   ④ 先钉住绝对时间，再分配 seq，最后按「记录→头→seq」写盘。
 *
 * 第 ④ 步的顺序决定了掉电后果的上界：最坏只丢最后一条，不会把整个队列写乱。
 */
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

/**
 * 出队 —— 只在**上报成功之后**调用（QoS 0 发出即算成功）。
 *
 * 顺序：先移 RAM、再推 head、最后写头。
 * 若掉电在「移了 RAM 但头没写」之间，重启后 head 还是旧值，
 * 这条会被重新读回来再发一次 —— 这是刻意的取舍：
 * **宁可重复上报（服务端按 seq 去重），也不能丢一条告警。**
 */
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

/**
 * 把事件时间格式化成 IoTDA 要求的 "yyyyMMddTHHmmssZ"（UTC）。
 *
 * 三种时间来源，优先级从高到低：
 *   1. epoch > 0        入队时就校过时，直接用钉住的绝对时间（跨重启也准）；
 *   2. 本次上电 + 已校时 用 tick 差值倒推（事件发生在校时之前）；
 *   3. 都不满足          返回 -1，让调用方**不带 eventTime 上报**，
 *                        由平台用接收时间兜底 —— 填一个错的时间比不填更糟，
 *                        会让告警在时间轴上排到错误的位置。
 *
 * ⚠️ 分支 2 必须判 origin==0：从 flash 恢复的事件 tick 是上一次上电的，
 *    现在减出来会是一个「几十天前」的负数时间。
 */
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
