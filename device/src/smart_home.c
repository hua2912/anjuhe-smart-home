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

#include "smart_home.h"

#include <stdio.h>
#include <stdbool.h>

#include "iot_errno.h"

#include "iot_pwm.h"
#include "iot_gpio.h"
#include "su_03t.h"
#include "iot.h"
#include "lcd.h"
#include "adc_key.h"
#include "components.h"
#include "lcd.h"
#include "picture.h"
#include "drv_mq2.h"
#include "string.h"
#include "los_task.h"    /* LOS_Msleep */
#include "reset.h"       /* RebootDevice：K4 硬重置用 */
#include "wifi_cfg.h"    /* wifi_cfg_clear：K4 清空已存 WiFi 配置 */
#include "drv_time.h"    /* NTP 校时：首页右下角显示 年-月-日 时:分 */

static bool auto_state = false;
static bool network_state = false;

/* 运行时阈值：初值取编译期宏，云端下发后覆盖。
 * 掉电不保存 —— 重启回默认是"安全侧"：宁可回到已知的演示值，
 * 也不要因为 flash 里留了一个错误值而在无人察觉时漏报。 */
double g_temp_alarm_c   = TEMP_ALARM_C;
double g_humi_alarm_pct = HUMI_ALARM_PCT;
double g_gas_alarm_ppm  = GAS_ALARM_PPM;

/**
 * 应用云端下发的阈值。整组校验通过才生效，否则**一个都不改**。
 *
 * 为什么不做「能改几个改几个」：阈值是一组判定条件，半套生效比不生效更危险 ——
 * 比如温度改成功了、可燃气没改，用户以为都改了，实际燃气还按旧值判，漏报时说不清。
 *
 * 为什么不落 flash：重启回默认是"安全侧"。flash 里留一个错误值（比如湿度被误设成 95）
 * 会在无人察觉时长期漏报；而回到演示默认值最多是"多响几次"，方向是安全的。
 */
bool threshold_apply(double temp_high, double humi_high, double gas_high)
{
    /* 范围与服务端 ThresholdService 保持一致：
     * 温度 5~60℃、湿度 20~95%、可燃气 100~5000ppm。
     * 越界整组拒绝，避免出现"温度改成功、气体没改"的半套阈值。 */
    if (!(temp_high >= 5.0 && temp_high <= 60.0)) {
        return false;
    }
    if (!(humi_high >= 20.0 && humi_high <= 95.0)) {
        return false;
    }
    if (!(gas_high >= 100.0 && gas_high <= 5000.0)) {
        return false;
    }
    g_temp_alarm_c   = temp_high;
    g_humi_alarm_pct = humi_high;
    g_gas_alarm_ppm  = gas_high;
    return true;
}
static bool presence_state = false;   /* 人体活动：true 有人 */

/* 门窗磁（干簧管，GPIO0_PB0）：true = 门开着。
 * 由主循环 door_poll() 消抖后写进来，在第 3 页最下面一行显示。
 * 这是 FR-4「长时间无活动」判定「人在不在家」的唯一硬证据，
 * 只看 PIR 的话老人出门买菜 4 小时就会被误报。 */
static bool door_open_state = false;

/* 手动报警开关：K3（KEY_UP）按一下开启，再按一下关闭。
 * 开启期间红灯常亮、蜂鸣器持续鸣叫，直到手动解除——与传感器自动判定互不影响。 */
static bool manual_alarm_state = false;

/* 屏幕分页：K6(KEY_RIGHT) 下一页，K5(KEY_LEFT) 上一页。
 *   第 1 页（首页）：老人界面「环境正常 / 环境异常」，异常时整屏红绿交替闪烁
 *   第 2 页：温度 / 湿度 / 光照 / 可燃气 + 人体活动
 *   第 3 页：三轴加速度 + 合模值 + 人体活动 + 门窗开关
 *   第 4 页：配网地址 http://<ip>（微信劫持 NFC 时改用此页手动配网）
 * 切页时整屏重画一次，否则上一页的字会残留（lcd_show_text 只覆盖自己画过的像素）。 */
#define LCD_PAGE_NUM    4
static int page_index = 0;
static int last_page_drawn = -1;

/* 老人首页状态：环境是否异常。主线程把传感器超阈值（温度>上限 / 湿度>上限 / 可燃气≥阈值）
 * 写进来，第 1 页据此显示「环境正常」或「环境异常」，异常时整屏红绿交替闪烁。
 * 注意：K3 手动求助是另一条告警（红灯+蜂鸣），不计入「环境异常」。 */
static bool g_env_abnormal = false;
/* 闪烁相位：true=红底 false=绿底，每次重绘翻转一次，约 1~1.5Hz 交替 */
static bool g_flash_state = false;

/* 加速度缓存，供第 2 页显示 */
static float acc_x = 0.0f;
static float acc_y = 0.0f;
static float acc_z = 0.0f;
static float acc_mag = -1.0f;

/* 配网页用的设备 IP：cfg_service_thread 联网后写入，第 3 页显示 http://<ip>。
 * 微信会劫持 http:// NFC 标签导致手机只弹出微信、没有浏览器选项，
 * 这一页让用户在浏览器里手动输入地址也能配网，不依赖系统 NFC 分发。 */
static char g_cfg_ip[24] = {0};

/* 灯光/风扇两个开关已按要求移除：菜单结构体、按键切换、云端与语音的开关指令全部下线。
 * 驱动（drv_light.c / drv_motor.c）保留并初始化为关闭状态，需要时可直接接回来。 */

/* 第 1 页版式：两列两行，行距 88，比原来三行宽松一倍
 *   左列 x=4   温度(y=72) / 湿度(y=160)
 *   右列 x=150 光照(y=72) / 可燃气(y=160)
 * 人体活动显示在标题右侧 (216, 4)，不占数据行。 */

/* 温度面板的初始化数据（第 1 页 左列 第 1 行）*/
lcd_display_board_t temp_db={
    .text={
        .fc=LCD_MAGENTA,
        .bc=LCD_WHITE,
        .font_size=24,
        .name="温度  25.5℃",
    },
    .base_x=4,
    .base_y=72,
};

/* 湿度面板的初始化数据（第 1 页 左列 第 2 行）*/
lcd_display_board_t humi_db={
    .text={
        .fc=LCD_MAGENTA,
        .bc=LCD_WHITE,
        .font_size=24,
        .name="湿度  55.5%",
    },
    .base_x=4,
    .base_y=160,
};

/* 亮度面板的初始化数据（第 1 页 右列 第 1 行）*/
lcd_display_board_t lum_db={
    .text={
        .fc=LCD_MAGENTA,
        .bc=LCD_WHITE,
        .font_size=24,
        .name="光照   320Lx",
    },
    .base_x=150,
    .base_y=72,
};
/* 可燃气面板的初始化数据（第 1 页 右列 第 2 行）*/
lcd_display_board_t gas_db={
    .text={
        .fc=LCD_MAGENTA,
        .bc=LCD_WHITE,
        .font_size=24,
        .name="可燃气  --ppm",
    },
    .base_x=150,
    .base_y=160,
};
/* 第 1 页显示的面板集合 */
lcd_display_board_t *lcd_dbs[] ={&temp_db,&humi_db,&lum_db,&gas_db};
/* 面板个数，供 lcd_db_show 用 */
#define LCD_DB_NUM  (sizeof(lcd_dbs)/sizeof(lcd_display_board_t *))

/***************************************************************
* 函数名称: lcd_dev_init
* 说    明: lcd初始化
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void lcd_dev_init(void)
{
    lcd_init();
    lcd_fill(0, 0, LCD_W, LCD_H, LCD_WHITE);
}

/**
 * @brief 按键处理函数
 * 
 * @param key_no 按键号
 */
void smart_home_key_process(int key_no)
{
    printf("smart_home_key_process:%d\n", key_no);

    /* K3 = KEY_UP（按下分压最低，约 10mV）：当报警装置的开关用，按一下开、再按一下关。
     * 其余三个键暂时不做动作，留给后续功能。 */
    if (key_no == KEY_UP)
    {
        /* K3：手动报警开关 */
        manual_alarm_state = !manual_alarm_state;
        printf("manual alarm -> %s\n", manual_alarm_state ? "ON" : "OFF");
    }
    else if (key_no == KEY_RIGHT)
    {
        /* K6：下一页 */
        page_index = (page_index + 1) % LCD_PAGE_NUM;
        printf("page -> %d\n", page_index);
    }
    else if (key_no == KEY_LEFT)
    {
        /* K5：上一页（加 LCD_PAGE_NUM 再取模，避免负数）*/
        page_index = (page_index + LCD_PAGE_NUM - 1) % LCD_PAGE_NUM;
        printf("page -> %d\n", page_index);
    }
    else if (key_no == KEY_DOWN)
    {
        /* K4：配网/出厂重置。按下即清空已保存的 WiFi 配置并重启，
         * 设备退回编译期默认账号重新联网，用于救活"输错 WiFi 永久失联"的死锁。
         * 这是硬重置，会抹掉网页配网保存过的账号密码（传感器/阈值等本就在代码里，无额外落盘数据）。*/
        printf("K4 reset: clearing saved wifi config, rebooting...\n");
        lcd_fill(0, 0, LCD_W, LCD_H, LCD_WHITE);
        lcd_show_text(4, 100, (char *)"Resetting...", LCD_RED, LCD_WHITE, 24, 0);
        LOS_Msleep(800);
        wifi_cfg_clear();
        RebootDevice(0);
    }
}

/***************************************************************
* 函数名称: smart_home_get_manual_alarm
* 说    明: 查询手动报警是否开启
* 参    数: 无
* 返 回 值: true 报警中
***************************************************************/
bool smart_home_get_manual_alarm(void)
{
    return manual_alarm_state;
}

/***************************************************************
* 函数名称: smart_home_clear_manual_alarm
* 说    明: 关闭手动报警（直接置 OFF，不做切换）
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void smart_home_clear_manual_alarm(void)
{
    if (manual_alarm_state)
    {
        manual_alarm_state = false;
        printf("manual alarm -> OFF (cleared with fall ack)\n");
    }
}
/**
 * @brief 物联网的指令处理函数
 * 
 * @param iot_cmd iot的指令
 */
void smart_home_iot_cmd_process(int iot_cmd)
{
    /* 灯光/风扇开关已下线；云端若下发这两个命令，只记录不执行 */
    printf("iot cmd ignored (switch removed): %d\n", iot_cmd);
}

/**
 * @brief 语音管家发出的指令
 * 
 * @param su03t_cmd 语音管家的指令
 */
void smart_home_su03t_cmd_process(int su03t_cmd)
{
    switch (su03t_cmd)
    {
        case temperature_get:
        {
            double temp,humi;

            sht30_read_data(&temp, &humi);
            su03t_send_double_msg(1, temp);
        }
            
            break;
        case humidity_get:
        {
            double temp,humi;
            sht30_read_data(&temp, &humi);

            su03t_send_double_msg(2, humi);
        }
            break;
        case illumination_get:
        {
            double lum;
            bh1750_read_data(&lum);
            su03t_send_double_msg(3, lum);
        }
            
            break;
        case alarm_on:
        {
            /* 语音「报警」：只开不关。
             * 这里故意不用 K3 那样的取反——老人求救时常连喊好几声，
             * 做成开关的话第二声就自己把求助关掉了。
             * 解除走机身上的 K3（按一下即关）或语音的「取消报警」0x0402。
             * 开着的时候红灯常亮 + 蜂鸣器持续鸣叫，与按 K3 的效果相同。 */
            manual_alarm_state = true;
            printf("su03t: alarm -> ON\n");
        }
            break;
        case alarm_off:
        {
            /* 语音「取消报警」：只关不切，说几次都不会把报警打开 */
            manual_alarm_state = false;
            printf("su03t: alarm -> OFF\n");
        }
            break;
        default:
            break;
    }
}


/***************************************************************
* 函数名称: lcd_show_home_time
* 说    明: 首页右下角显示当前时间（24px ASCII，例：2026-10-28 15:21）
*           没校时成功就直接不画，避免显示 1970 这类假时间误导老人。
***************************************************************/

/* 位置常量：每个 24px ASCII 字符宽 12px，16 个字符共 192px，
 * 靠右下角摆并留 4px 边距 → x=124, y=212 */
#define HOME_TIME_SIZE  24
#define HOME_TIME_LEN   16
#define HOME_TIME_W     (HOME_TIME_LEN * 12)
#define HOME_TIME_X     (LCD_W - HOME_TIME_W - 4)
#define HOME_TIME_Y     (LCD_H - HOME_TIME_SIZE - 4)

/* ⚠️ 这里不能用 lcd_show_text 画整串：它内部有自动换行，判据是
 *    cur_x > LCD_W - font_size（= 320-24 = 296），
 *    而从 x=124 起画满 16 个字符会到 316，最后一个字符会被甩到下一行。
 *    逐字符调 lcd_show_char 就没有这个问题。 */
static void lcd_show_home_time(uint16_t fg, uint16_t bg)
{
    char txt[24] = {0};
    int year = 0;
    int mon = 0;
    int day = 0;
    int hour = 0;
    int min = 0;
    int i = 0;

    if (drv_time_valid() == 0)
    {
        return;
    }

    drv_time_get(&year, &mon, &day, &hour, &min, NULL);
    sprintf(txt, "%04d-%02d-%02d %02d:%02d", year, mon, day, hour, min);

    for (i = 0; (i < HOME_TIME_LEN) && (txt[i] != '\0'); i++)
    {
        lcd_show_char(HOME_TIME_X + i * (HOME_TIME_SIZE / 2), HOME_TIME_Y,
                      (uint8_t)txt[i], fg, bg, HOME_TIME_SIZE, 0);
    }
}

/**
 * 画当前页 —— 由主线程每拍调用一次，`page_index` 决定画哪一页。
 *
 * 四个页面的定位（详见文件头 page_index 的注释）：
 *   0 首页「环境正常/异常」给老人看；1 环境读数；2 加速度/门磁；3 配网 IP。
 *
 * 刷新策略是**按需 + 整屏**，不是局部脏矩形：
 *   - 切页：整屏 fill 一次（lcd_show_text 只覆盖自己画过的像素，不清会残留上一页）；
 *   - 第 0 页正常态：每拍整屏重画 → 所以静止时能看到"白幕从上往下刷"，
 *     这是 lcd_fill 逐像素单字节写的固有限制（见 lcd.c 里 lcd_fill 的注释）；
 *   - 第 1/2/3 页：只在数值变化时覆盖自己那块区域，不整屏 fill，所以看不到这种现象。
 *
 * ⚠️ 可优化点（当前未做）：第 0 页正常态没有"内容没变就不重画"的判断，
 *    3 秒一拍就整屏刷一次。正确做法是给（环境状态, WiFi 状态, 分钟级时间）
 *    算一个签名，与上次相同就直接 return；注意**切页时必须把签名作废**，
 *    否则翻回首页会因为"签名没变"而停在刚被清空的白屏上。
 */
void lcd_show_ui(void)
{
    char buf[24] = {0};
    char page_tag[8] = {0};

    /* 切页时整屏清一次：lcd_show_text 只覆盖自己画过的像素，不清屏会残留上一页的字 */
    if (page_index != last_page_drawn)
    {
        lcd_fill(0, 0, LCD_W, LCD_H, LCD_WHITE);
        last_page_drawn = page_index;
    }

    if (page_index == 0)
    {
        /* 第 1 页（首页）：老人界面。整屏只有一个大状态「环境正常 / 环境异常」。
         *   异常 = 温度/湿度/可燃气任一超阈值（K3 手动求助是另一条告警，不计入）。
         *   异常时整屏红绿交替闪烁，让视力不好的老人一眼就知道出事了。
         *   闪烁只在此页生效，翻到别的页就停。 */
        /* 状态字用 48px 大字（专门补的 tfont48：环/境/正/常/异），
         * 4 个字共 4*48=192px 宽，屏幕 320 宽 → x=(320-192)/2=64 居中；
         * 屏幕 240 高 → y=(240-48)/2=96 垂直居中，且不会压到顶部标题栏。 */
        if (g_env_abnormal)
        {
            /* 翻转相位并整屏填充红/绿，再居中写「环境异常」；
             * 红底用白字、绿底用黑字，保证两种底色下都看得清。 */
            g_flash_state = !g_flash_state;
            uint16_t bg = g_flash_state ? LCD_RED : LCD_GREEN;
            uint16_t fg = g_flash_state ? LCD_WHITE : LCD_BLACK;
            lcd_fill(0, 0, LCD_W, LCD_H, bg);
            lcd_show_chinese(64, 96, (uint8_t *)"环境异常", fg, bg, 48, 0);
            /* 时间跟着 flash 的前景色走，保证每一帧都看得清 */
            lcd_show_home_time(fg, bg);
        }
        else
        {
            /* 正常：白底 + 通用标题栏 + 居中绿色「环境正常」 */
            lcd_fill(0, 0, LCD_W, LCD_H, LCD_WHITE);
            sprintf(page_tag, "1/%d", LCD_PAGE_NUM);
            lcd_show_text(56, 4, page_tag, LCD_GRAY, LCD_WHITE, 24, 0);
            lcd_show_chinese(112, 0, (uint8_t *)"安居鹤", LCD_RED, LCD_WHITE, 32, 0);
            lcd_show_picture(280, 0, 32, 32, network_state ? img_wifi_on : img_wifi_off);
            lcd_show_chinese(64, 96, (uint8_t *)"环境正常", LCD_GREEN, LCD_WHITE, 48, 0);
            /* 右下角时间：用黑色保证对比度，但不用红/品红，跟告警色区分开 */
            lcd_show_home_time(LCD_BLACK, LCD_WHITE);
        }
        return;
    }

    /* 其余页通用标题栏：左侧页码、中间标题、右上角 WiFi 图标（屏上唯一保留的图片）*/
    sprintf(page_tag, "%d/%d", page_index + 1, LCD_PAGE_NUM);
    lcd_show_text(56, 4, page_tag, LCD_GRAY, LCD_WHITE, 24, 0);
    lcd_show_chinese(112, 0, (uint8_t *)"安居鹤", LCD_RED, LCD_WHITE, 32, 0);
    lcd_show_picture(280, 0, 32, 32, network_state ? img_wifi_on : img_wifi_off);

    if (page_index == 1)
    {
        /* 第 2 页：环境数据两列两行 */
        lcd_db_show(lcd_dbs, LCD_DB_NUM);
    }
    else if (page_index == 2)
    {
        /* 第 3 页：加速度 + 人体活动 + 门窗开关。
         * y=72 合模值，y=136 三轴同一行，y=200 门窗，右上角人体活动。
         * 全部定宽格式化，位数变化不留残影。 */
        lcd_show_text(216, 4, presence_state ? (char *)"有人" : (char *)"无人",
            presence_state ? LCD_RED : LCD_MAGENTA, LCD_WHITE, 24, 0);

        if (acc_mag < 0.0f)
        {
            sprintf(buf, "加速度 --.-g");
            lcd_show_text(4, 72, buf, LCD_GRAY, LCD_WHITE, 24, 0);
        }
        else
        {
            sprintf(buf, "加速度 %4.1fg", acc_mag);
            lcd_show_text(4, 72, buf, (acc_mag > 2.0f) ? LCD_RED : LCD_MAGENTA,
                          LCD_WHITE, 24, 0);
        }

        /* 三轴同一行显示（原来 X/Y 一行、Z 单独一行，用户要求合并成一行）。
         * 列位置按最坏宽度算过：单列 "X"+"-16.00" 共 7 个 ASCII 字符 = 7×12 = 84px，
         * 204 + 84 = 288 < LCD_W-font_size(296)，不会触发 lcd_show_text 的自动换行。
         * %5.2f 定宽，数值位数变化时不会留残影；单位 g 见上一行合模值。 */
        sprintf(buf, "X%5.2f", acc_x);
        lcd_show_text(4, 136, buf, LCD_MAGENTA, LCD_WHITE, 24, 0);

        sprintf(buf, "Y%5.2f", acc_y);
        lcd_show_text(104, 136, buf, LCD_MAGENTA, LCD_WHITE, 24, 0);

        sprintf(buf, "Z%5.2f", acc_z);
        lcd_show_text(204, 136, buf, LCD_MAGENTA, LCD_WHITE, 24, 0);

        /* 门窗开关：本页最后一行 y=200（三轴在 136，两者不冲突）。
         * 关门用品红（同本页其它正常读数）、开门用红——门开着意味着有人进出，
         * 比「关着」更值得瞟一眼，语义色与右上角「有人」一致。
         * 文案 4 个汉字共 96px，从 x=4 起只到 100，远不到 296 的换行线。
         * 「门」「窗」是这次新补进 tfont24 的两个字（原来只有 开/关/打/闭）。 */
        lcd_show_text(4, 200, door_open_state ? (char *)"门窗打开" : (char *)"门窗关闭",
                      door_open_state ? LCD_RED : LCD_MAGENTA, LCD_WHITE, 24, 0);
    }
    else
    {
        /* 第 4 页：配网地址。微信会劫持 http:// NFC 标签、只弹微信不给出浏览器选项，
         * 这一页把 http://<ip> 直接显示出来，手机用浏览器打开该地址即可配网，
         * 不依赖系统 NFC 分发。文案改为中文（缺字已补进 lcd_font.h 的 tfont24）。 */
        char url[40] = {0};

        lcd_show_text(4, 64, (char *)"配置网址", LCD_MAGENTA, LCD_WHITE, 24, 0);
        if (g_cfg_ip[0] == 0)
        {
            lcd_show_text(4, 100, (char *)"等待获取IP", LCD_GRAY, LCD_WHITE, 24, 0);
        }
        else
        {
            sprintf(url, "http://%s", g_cfg_ip);
            lcd_show_text(4, 100, url, LCD_RED, LCD_WHITE, 24, 0);
        }

        lcd_show_text(4, 148, (char *)"手机浏览器打开", LCD_MAGENTA, LCD_WHITE, 24, 0);
        lcd_show_text(4, 176, (char *)"或碰NFC标签", LCD_MAGENTA, LCD_WHITE, 24, 0);
        lcd_show_text(4, 204, (char *)"即可修改WiFi", LCD_MAGENTA, LCD_WHITE, 24, 0);
    }
}

/***************************************************************
* 函数名称: lcd_set_temperature
* 说    明: 设置温度显示
* 参    数: double temperature 温度
* 返 回 值: 无
***************************************************************/
void lcd_set_temperature(double temperature)
{
    sprintf(temp_db.text.name, "温度 %5.1f℃", temperature);
    /* 对温度做「过高 / 过低 / 正常」的区分（只用字色，不用图标）。
     * 两端都要变红：老人看到 0℃ 的红字才知道"这不是冷，是出事了"。
     * 判据与主循环的 alarm_temp 严格一致，不会出现"屏上红了但不报警"。 */
    if ((temperature > g_temp_alarm_c) || (temperature < TEMP_ALARM_LOW_C))
    {
        temp_db.text.fc = LCD_RED;
    }
    else
    {
       temp_db.text.fc = LCD_MAGENTA;
    }
}

/***************************************************************
* 函数名称: lcd_set_humidity
* 说    明: 设置湿度显示
* 参    数: double humidity 湿度
* 返 回 值: 无
***************************************************************/
void lcd_set_humidity(double humidity)
{
    sprintf(humi_db.text.name, "湿度 %5.1f%%", humidity);

    /* 湿度过高同样标红，与温度、可燃气一致 */
    if (humidity > g_humi_alarm_pct)
    {
        humi_db.text.fc = LCD_RED;
    }
    else
    {
        humi_db.text.fc = LCD_MAGENTA;
    }
}

/***************************************************************
* 函数名称: lcd_set_illumination
* 说    明: 设置光照强度显示
* 参    数: double illumination 光照强度
* 返 回 值: 无
***************************************************************/
void lcd_set_illumination(double illumination)
{
    sprintf(lum_db.text.name, "光照 %5.0fLx", illumination);

}

/***************************************************************
* 函数名称: lcd_set_gas
* 说    明: 设置可燃气浓度显示
* 参    数: ppm 浓度，< 0 表示传感器尚未校准/无效，显示 "--ppm"
* 返 回 值: 无
***************************************************************/
void lcd_set_gas(double ppm)
{
    if (ppm < 0)
    {
        sprintf(gas_db.text.name, "可燃气%4sppm", "--");
        gas_db.text.fc = LCD_GRAY;
        return;
    }

    /* 显示上限钳到 9999：5 位数时 "ppm" 的第 2 个 p 画完 cur_x 已到 306 > 296，
     * 最后一个 m 会被甩到下一行。仅影响屏显，云端上报仍用 drv_mq2 的原始值。 */
    if (ppm > 9999.0)
    {
        ppm = 9999.0;
    }

    /* 去掉「可燃气」与数值之间的空格，才能把 ppm 塞进 x=150 起的 146px 预算：
     *   可燃气(72) + 4 位数值(48) + ppm(36) = 156，结束于 306。
     * lcd_show_text 的换行判据是「画完一个字符后 cur_x > 296」，
     * 306 出现在最后一个字符画完之后、while 已退出，所以不会把尾巴甩到下一行。
     * 若保留空格（+12）或数值用 %5.0f（+12），"p" 之后还会剩字符，就会换行压坏版面。 */
    sprintf(gas_db.text.name, "可燃气%4.0fppm", ppm);

    /* 超阈值字变红，做本地告警提示 */
    gas_db.text.fc = (ppm >= g_gas_alarm_ppm) ? LCD_RED : LCD_MAGENTA;
}

/***************************************************************
* 函数名称: lcd_set_presence
* 说    明: 设置人体活动状态显示
* 参    数: present true 有人 false 无人
* 返 回 值: 无
***************************************************************/
void lcd_set_presence(bool present)
{
    presence_state = present;
}

/***************************************************************
* 函数名称: lcd_set_door
* 说    明: 设置门窗开关状态显示（第 3 页最后一行）
* 参    数: open true 门开 false 门关
* 返 回 值: 无
***************************************************************/
void lcd_set_door(bool open)
{
    door_open_state = open;
}

/***************************************************************
* 函数名称: lcd_set_accel
* 说    明: 缓存加速度数据，供第 2 页绘制（第 2 页在 lcd_show_ui 里直接画）
* 参    数: x/y/z 三轴分量 g；mag 合模值 g，小于 0 表示读取失败
* 返 回 值: 无
***************************************************************/
void lcd_set_accel(float x, float y, float z, float mag)
{
    acc_x = x;
    acc_y = y;
    acc_z = z;
    acc_mag = mag;
}

/***************************************************************
* 函数名称: lcd_set_cfg_ip
* 说    明: 保存设备联网后的 IP，供第 3 页显示配网地址
* 参    数: ip 点分十进制字符串，NULL 或空串忽略
* 返 回 值: 无
***************************************************************/
void lcd_set_cfg_ip(const char *ip)
{
    if (ip == NULL)
    {
        return;
    }
    strncpy(g_cfg_ip, ip, sizeof(g_cfg_ip) - 1);
    g_cfg_ip[sizeof(g_cfg_ip) - 1] = 0;
}

void lcd_set_network_state(int state){
    network_state = state;
}

/* 主线程判定环境是否异常后写进来，驱动老人首页的「环境正常 / 环境异常」与红绿闪烁 */
void lcd_set_env_abnormal(bool abnormal)
{
    g_env_abnormal = abnormal;
}

/* 仅在老人首页（第 1 页）且异常时为 true，主线程据此把刷新间隔收紧到 ~400ms 形成可见闪烁 */
bool smart_home_flash_active(void)
{
    return (page_index == 0) && g_env_abnormal;
}

/***************************************************************
* 函数名称: smart_home_get_page
* 说    明: 当前页码，供主线程决定刷新节奏
* 参    数: 无
* 返 回 值: 0=首页 1=环境数据 2=加速度 3=配网
***************************************************************/
int smart_home_get_page(void)
{
    return page_index;
}

/***************************************************************
* 函数名称: lcd_set_auto_state
* 说    明: 设置自动模式状态显示
* 参    数: bool state true：显示"打开" false：显示"关闭"
* 返 回 值: 无
***************************************************************/
void lcd_set_auto_state(bool state)
{



    // if (state)
    // {
    //     lcd_show_chinese(77, 204, "开启", LCD_RED, LCD_WHITE, 24, 0);
    // }
    // else
    // {
    //     lcd_show_chinese(77, 204, "关闭", LCD_RED, LCD_WHITE, 24, 0);
    // }
}
