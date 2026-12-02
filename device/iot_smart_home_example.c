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

#include <stdio.h>
#include <stdbool.h>
#include <string.h>
#include <math.h>

#include "los_task.h"
#include "ohos_init.h"
#include "cmsis_os.h"
#include "config_network.h"
#include "smart_home.h"
#include "smart_home_event.h"
#include "su_03t.h"
#include "iot.h"
#include "lcd.h"
#include "adc_key.h"
#include "drv_mq2.h"
#include "drv_pir.h"
#include "drv_door.h"    /* 门窗磁：GPIO0_PB0，第 3 页显示 */
#include "drv_beep.h"
#include "drv_light.h"
#include "drv_mpu6050.h"
#include "drv_fall.h"
#include "wifi_cfg.h"
#include "cfg_httpd.h"
#include "drv_nfc.h"
#include "drv_time.h"    /* NTP 校时：首页右下角显示时间用 */
#include "los_tick.h"    /* LOS_TickCountGet：MQTT 上报限流计时 */
#include "reset.h"       /* RebootDevice：cfg_service 自检回退用 */
#include "alarm_queue.h" /* 断网期间的告警事件缓存，重连后补报到云端 */

/* 队列里存的 cause 数字 → 上报用的字符串。
 * 放在文件级：入队时记原因、补报时发原因，两处都要用。 */
static const char *evt_cause_str(uint8_t cause)
{
    switch (cause)
    {
        case EVT_CAUSE_GAS:  return "gas";
        case EVT_CAUSE_TEMP: return "temp";
        case EVT_CAUSE_HUMI: return "humi";
        default:             return "";
    }
}

/* 云端属性上报周期。按时间限流而不是按循环拍数：
 * 加速度页刷新间隔会收紧到 500ms，若仍按「每 5 拍一次」上送，
 * 上报频率会从 15s 掉到 2.5s，白白刷云平台和流量。 */
#define MQTT_PERIOD_MS  10000

/* FR-2.6 语音询问窗口：跌倒判出后先问 7 秒，这段时间不声光、不上云。
 * 窗口结束时若老人没按 K3，才真正进入告警（红灯+蜂鸣+fallStatus=ON）。
 * 询问窗口内按固定间隔重播同一条词条，形成"一直在问"的效果——
 * 模块本身不支持循环播放，只能由 MCU 反复下发。
 * ⚠️ 间隔要略大于词条实际时长，否则会打断正在播的那句；
 *    录完语音后按实际长度调这个值（2.5s 对 2 秒左右的短句合适）。 */
#define FALL_ASK_MS             7000
#define FALL_ASK_INTERVAL_MS    2500

/* 7 秒无人应答后进入正式告警，语音改为循环播「救命」，间隔同样按固定时间重发。
 * 直到按 K3 才停 —— 和蜂鸣器一起构成"持续求助"。
 * ⚠️ 同样要略大于「救命」词条的实际时长。 */
#define FALL_SOS_INTERVAL_MS    2500

/* 门开昏迷判定：门磁为「开」且 PIR 连续这么久没有检测到活动 → 按昏迷处理。
 *
 * 为什么是「门开」才判：门关着时的无活动是 FR-4「长时间无活动」的范畴（阈值 4 小时），
 * 而且老人睡觉、静坐都会长时间无活动；门开着却 20 秒没人动，才说明
 * "人刚进来（或正要出去）却突然不动了"，这一步用一个 20 秒的短窗口是合理的。
 *
 * 这里只认「20 秒内 PIR 一次都没触发」，不是"PIR 电平 20 秒没翻转"——
 * PIR 保持高电平说明一直有人在动，恰恰不该报警。 */
#define DOOR_COMA_MS            20000

/* 同一段「门开着 + 没活动」最多多久重新问一次。
 *
 * 起因：原先只有一个布尔量 g_coma_fired，只有「门关上」才复位，于是门一直开着、
 * 老人一直不动时，整段场景**只会问一次**，现场测试反馈"怎么只报了一次"。
 *
 * 改成冷却窗：问过一次之后要等满 10 分钟才有资格再问。
 *  · 现场按 K3 解除后，10 分钟到了还是没人动 → 重新问一遍，
 *    避免"报了一次，之后彻底安静"——真正的昏迷恰恰是持续的；
 *  · 门一关上立刻复位，不用等 10 分钟，演示时关门再开就能重来；
 *  · 已经在正式告警中（没人按 K3）不重复问：声光本来就没停，
 *    再插一次询问只会把正在循环的「救命」打断，还容易被当成新事件。 */
#define COMA_RETRIGGER_MS       (10 * 60 * 1000)

/* 门开昏迷只在「白天清醒时段」判定：上午 [08:00, 12:00) + 下午 [14:00, 22:00)。
 *
 * 两段之间为什么挖掉 12:00~14:00（2026-11-05 用户要求）：
 * 午休时段老人常在沙发上打盹、阳台乘凉、饭后坐着不动，门（含阳台推拉门）
 * 开着反而是常态。20 秒的短窗口在午休里误报概率最高，一旦把子女叫回来两次，
 * 这个功能就会被关掉，反而更危险。
 * 夜间（22:00~次日 8:00）同样不判——起夜、倒垃圾、关窗、看看外面都很常见。
 * 夜里和午休真出事还有跌倒（FR-2.5）、K3 求助、4 小时无活动三条通道兜着，
 * 门开昏迷只是这几条之外的补充判据，不是唯一依靠。 */
#define COMA_HOUR_AM_BEGIN      8
#define COMA_HOUR_AM_END        12
#define COMA_HOUR_PM_BEGIN      14
#define COMA_HOUR_PM_END        22

/* 环境异常语音播报间隔（温度 / 湿度 / 可燃气三条词条共用）。
 * 用 tick 定间隔而不是「每拍播一次」：主循环节拍在 400ms(首页闪烁) 
 * 和 3000ms(其它页) 之间跳，而 beep_beep(300) 又会在每拍额外阻塞 300ms，
 * 按拍算根本不控不住节奏，会变成一阵乱喊。
 * ⚠️ 要略大于词条的实际时长，否则会打断正在播的那句。
 * 最长的一条「可燃气体异常请立即离开」约 3.5s，留到 5s 有 1.5s 的间隙，
 * 听感上是"一直在报"，又不会自己咬自己。 */
#define ENV_ALARM_VOICE_MS      5000

/* 编译期默认 WiFi。网页配网保存过就以 flash 里的为准，这里只是兜底 */
#define ROUTE_SSID      "YourWiFiSSID"      // WiFi账号（改成你自己的）
#define ROUTE_PASSWORD "YourWiFiPassword"  // WiFi密码

/* 当前生效的 SSID，配置页要显示它 */
static char g_route_ssid[32] = ROUTE_SSID;
static char g_route_pwd[32]  = ROUTE_PASSWORD;

/* FR-2.5 跌倒告警：锁存标志，一旦置位就一直报警，只有现场按 K3 才解除。
 * 不设超时自动停——跌倒是需要人确认的事件，自动停会让监护端误以为「人没事」，
 * 而实际上可能根本没人看到告警。需求文档 §8.5：撤销权归现场/老人。 */
static bool g_fall_alarm_active = false;
static unsigned int g_fall_alarm_count = 0;

/* FR-2.6 语音询问窗口：结束时刻 + 上次播报时刻（tick，1 tick = 1ms）。
 * g_fall_ask_end != 0 表示"S 正在询问、还没进入告警"。 */
static UINT32 g_fall_ask_end = 0;
static UINT32 g_last_ask_tick = 0;

/* 告警期间「救命」的重播时刻 */
static UINT32 g_last_sos_tick = 0;

/* 环境异常「环境异常」的上次播报时刻 */
static UINT32 g_last_env_tick = 0;

/* 温度或可燃气超阈值 = 需要"一直播报 + 蜂鸣器持续鸣叫"的紧急态。
 * 单独存一个全局，是因为 wait_ms 在每拍循环的最开头就要算，
 * 那时本拍的采样还没做，只能吃上一拍的结论（和 g_fall_alarm_active 一个道理）。 */
static bool g_env_urgent = false;

/* 配网握手标志：1 = 本线程已经停在安全睡眠点、不再碰任何 socket。
 * cfg_httpd 的 cfg_apply_thread 必须先看到它为 1 才允许 SetWifiModeOff，
 * 否则会在 MQTTYield 读写数据包的中途拆掉 lwIP netif，socket 变成野指针
 * → HardFault（现场表现就是"配网有时死机"）。声明见 cfg_httpd.h。 */
volatile int g_mqtt_parked = 0;

/* 门开昏迷判定的三个静态量：
 *   g_pir_last / g_pir_change_tick —— 跟踪 PIR 电平最近一次翻转的时刻
 *   g_coma_last_fire_tick          —— 上次「问」的时刻，0 = 本段开门还没问过
 *   g_door_last                    —— 上一拍的门磁状态，用来抓开/关两个沿
 * 复位规则（两个出口）：
 *   ① 门一关上 → 归零，下次开门立刻重新武装（演示关一次门就能重来）；
 *   ② 满 COMA_RETRIGGER_MS(10 分钟) → 允许再问一次（解除之后仍然没人动）。
 * 之所以从布尔量换成时刻，就是因为「只问一次」这个语义不够用。 */
static bool   g_pir_last = false;
static UINT32 g_pir_change_tick = 0;
static UINT32 g_coma_last_fire_tick = 0;
static bool   g_door_last = false;

/* 门开昏迷是否落在允许判定的时段（[08:00,12:00) 或 [14:00,22:00)）。
 *
 * ⚠️ 未校时怎么办：本板没有掉电保持的 RTC，每次上电都要联网 NTP 才有时钟。
 *    没校上时按「在时间窗内」处理（fail-open）——宁可多报不可漏报，
 *    不能让"网还没连上"把安全功能悄悄关掉。
 *    代价是：断网且夜里开机时会失去夜间豁免。现场可通过串口那行
 *    "coma: time not synced" 看出来现在走的是哪条分支。 */
static bool coma_in_time_window(void)
{
    int hour = 0;

    if (drv_time_valid() == 0)
    {
        return true;
    }

    /* 只要小时，其余传 NULL（drv_time_get 内部逐项判空，安全） */
    drv_time_get(NULL, NULL, NULL, &hour, NULL, NULL);

    /* 两段都按「含头不含尾」判：12:00 整和 22:00 整都不算。
     * 边界取整点，现场串口日志对时间好核对，不用记分钟。 */
    return ((hour >= COMA_HOUR_AM_BEGIN) && (hour < COMA_HOUR_AM_END)) ||
           ((hour >= COMA_HOUR_PM_BEGIN) && (hour < COMA_HOUR_PM_END));
}

#define MSG_QUEUE_LENGTH                                16
#define BUFFER_LEN                                      50


/***************************************************************
 * 函数名称: iot_thread
 * 说    明: 联网线程 —— WiFi 连接 + MQTT 收发 + 断网重连
 *
 * 职责边界（和其它线程的分工）：
 *   - 本线程只负责「把数据送出去」和「收平台下发」，不读传感器、不刷屏；
 *   - 刷屏与判定在 smart_home_thread，配网在 cfg_service_thread /
 *     cfg_apply_thread，三者在 WiFi 上只以「标志位握手」，不共享 socket。
 *
 * 与配网线程的约定（见下方 reconnect 段）：
 *   g_cfg_testing = apply 线程说"我要关网了"；
 *   g_mqtt_parked = 本线程回"我已经停手，你可以关"。
 *   两个标志构成一个确定性握手，取代了原来靠 sleep 猜时序的做法。
 *
 * ⚠️ 已知缺陷（未修，属于健壮性债）：
 *   SetWifiModeOn() 失败时这里直接 return，线程退出后**再也不会重连**。
 *   平时不出现（WiFi 一般都能连上），但路由器刚重启的那几秒正好卡上，
 *   设备就永久失联，只能断电重启。正确写法是 LOS_Msleep(5000); goto reconnect;
 ***************************************************************/
void iot_thread(void *args) {
  uint8_t mac_address[12] = {0x00, 0xdc, 0xb6, 0x90, 0x01, 0x00,0};

  char ssid[32]=ROUTE_SSID;
  char password[32]=ROUTE_PASSWORD;
  char mac_addr[32]={0};

  FlashDeinit();
  FlashInit();

  /* 网页配网改过就用 flash 里的，没改过才用编译期默认值。
   * 必须在 FlashInit 之后读，VendorGet 依赖 flash 已初始化。 */
  if (wifi_cfg_load(ssid, sizeof(ssid), password, sizeof(password)))
  {
    strncpy(g_route_ssid, ssid, sizeof(g_route_ssid) - 1);
    g_route_ssid[sizeof(g_route_ssid) - 1] = 0;
    strncpy(g_route_pwd, password, sizeof(g_route_pwd) - 1);
    g_route_pwd[sizeof(g_route_pwd) - 1] = 0;
  }

  VendorSet(VENDOR_ID_WIFI_MODE, "STA", 3); // 配置为Wifi STA模式
  VendorSet(VENDOR_ID_MAC, mac_address, 6); // 多人同时做该实验，请修改各自不同的WiFi MAC地址
  VendorSet(VENDOR_ID_WIFI_ROUTE_SSID, ssid, sizeof(ssid));
  VendorSet(VENDOR_ID_WIFI_ROUTE_PASSWD, password,sizeof(password));

reconnect:
  SetWifiModeOff();
  int ret = SetWifiModeOn();
  if(ret != 0){
    printf("wifi connect failed,please check wifi config and the AP!\n");
    return;
  }
  mqtt_init();

  while (1) {
    /* ---- 配网握手：apply 线程要关 netif 之前，本线程必须先停手 ----
     * MQTTYield 一次阻塞最多 5 秒，全程在读写 socket；而 cfg_apply_thread
     * 此刻要 SetWifiModeOff 拆掉 netif。两边撞上 = 野指针 + HardFault，
     * 所以标志检查必须在 yield **之前**（原来放在 yield 之后，窗口 5 秒，
     * 几乎每次配网都会撞上，只是撞上时在不在收包决定了崩不崩）。 */
    if (g_cfg_testing) {
      g_mqtt_parked = 1;      /* 告诉 apply 线程：我已经停了，可以关网 */
      LOS_Msleep(200);
      continue;
    }
    g_mqtt_parked = 0;        /* 我要开始跑 MQTT 了 */

    if (!wait_message()) {
      /* 刚从 yield 出来时标志可能才被置 1（窗口仍是 5s）：
       * 这时的"断线"是配网关网造成的，不是真掉线。
       * 直接重连会和 apply 线程抢 WiFi，所以这里再判一次。 */
      if (g_cfg_testing) {
        g_mqtt_parked = 1;
        LOS_Msleep(200);
        continue;
      }
      goto reconnect;
    }
    LOS_Msleep(1);
  }
}


/***************************************************************
 * 函数名称: cfg_service_thread
 * 说    明: WiFi 拿到 IP 之后：
 *           ① 起 80 端口的配置页（手机碰 NFC 打开设备 IP 就能改 WiFi）
 *           ② 把 http://<ip> 写进板载 NFC 标签
 *           顺序不能反：写 EEPROM 每页有 3s 等待，放前面会把配置页推迟十几秒。
 * 参    数: 无
 * 返 回 值: 无
 ***************************************************************/
void cfg_service_thread(void *args)
{
    WifiLinkedInfo wifi_info = {0};
    char ip[20] = {0};
    int retry = 0;

    (void)args;

    /* 先让 WiFi 起来，别在 SetWifiModeOn 之前就去查链路状态 */
    LOS_Msleep(3000);

    /* 从 SetWifiModeOn 到 DHCP 拿到地址要等几秒，最多等 30s */
    while (retry++ < 60)
    {
        memset(&wifi_info, 0, sizeof(wifi_info));
        if (GetLinkedInfo(&wifi_info) == WIFI_SUCCESS &&
            wifi_info.connState == WIFI_CONNECTED &&
            wifi_info.ipAddress != 0)
        {
            strncpy(ip, inet_ntoa(wifi_info.ipAddress), sizeof(ip) - 1);
            break;
        }
        LOS_Msleep(500);
    }

    if (ip[0] == 0)
    {
        char tssid[32] = {0};
        char tpwd[32] = {0};

        /* 没拿到 IP：若曾经网页配网保存过（非默认）账号却连不上，说明那组账号
         * 错了，清掉它退回编译期默认账号并重启，避免"输错 WiFi 永久失联"的死锁。
         * 默认账号本身就连不上（如路由器暂时关了）则不清除，只返回，由用户修路由器或按 K4。 */
        if (wifi_cfg_load(tssid, sizeof(tssid), tpwd, sizeof(tpwd)))
        {
            printf("cfg_service: saved config failed to connect, clear and reboot to default\n");
            wifi_cfg_clear();
            LOS_Msleep(500);
            RebootDevice(0);
        }

        printf("cfg_service: no ip, config page and nfc disabled\n");
        return;
    }

    printf("cfg_service: device ip = %s\n", ip);

    /* 把 IP 透传给 UI：第 3 页会显示 http://<ip>，
     * 微信劫持 NFC 时用户也能在手机浏览器里手动打开配网。 */
    lcd_set_cfg_ip(ip);

    /* ① 先把配置页（HTTP 80 端口）挂起来，手机浏览器手动输入地址即可配网。
     *    比 NFC 标签稳：不依赖系统 NFC 分发，也不会触发整机重启。 */
    cfg_httpd_start(g_route_ssid, g_route_pwd);

    /* ② 写 NFC 标签这一步【暂时禁用】：
     *    drv_nfc_write_url -> nfc_init -> NT3HI2cInit 在开机阶段会写 GRF 寄存器(0x41050000)
     *    并重配 GPIO0_D 做 I2C2，实测直接把整块板子带崩（hard fault -> 整机反复重启、
     *    屏幕卡死、所有按键失效）。先拿掉它，等设备稳定后再用串口日志定位 GRF/I2C 那一步。
     *    配网改成「屏幕第 3 页显示 http://<ip>，手机浏览器手动打开」即可，功能不受影响。 */
    /* drv_nfc_write_url(ip); */
}


/***************************************************************
 * 函数名称: smart_home_thread
 * 说    明: 业务主线程 —— 采集、判定、声光语音、刷屏、入队
 *
 * 为什么这些事全挤在一个线程里：
 *   256KB 内存下，多开一个线程就多一份栈（这里 8192）。而采集/判定/刷屏
 *   之间是严格顺序依赖的（先读传感器才能判、判完才能决定屏幕画什么），
 *   拆开反而要加锁和消息队列。所以只有真正独立的活才另起线程：
 *   跌倒（100Hz 定时采样）、联网、配网、按键、校时。
 *
 * 节拍（wait_ms）是自适应的，不是固定值：
 *   - 500ms  正在语音询问 / 告警激活 / 有环境紧急态 —— 要快速响应和闪屏
 *   - 500ms  停在第 2 页（看实时读数）或门磁处于打开
 *   - 3000ms 其余情况（首页/第 3 页），省 CPU 也省 SPI 刷屏
 * 这个值直接决定 MQTT 上报的密度，但上报另有 MQTT_PERIOD_MS 时间限流，
 * 所以调快节拍不会把流量刷爆。
 ***************************************************************/
void smart_home_thread(void *arg)
{
    double *data_ptr = NULL;

    e_iot_data iot_data = {0};

    i2c_dev_init();
    lcd_dev_init();
    motor_dev_init();
    light_dev_init();
    beep_dev_init();    /* 蜂鸣器：PWM5_M0 = GPIO0_PC5 */
    su03t_init();
    mq2_dev_init();     /* 可燃气：ADC4 */
    pir_dev_init();     /* 人体红外：GPIO0_PA3 */
    door_dev_init();    /* 门窗磁：GPIO0_PB0（内部上拉，两线干簧管直接对地）*/
    mpu6050_dev_init(); /* 三轴加速度：I2C0_M2 / 0x68（内部含 1s 上电稳定延时）*/

    /* FR-2.5 三阶段跌倒判定：独立线程 100Hz 采样，必须放在 mpu6050 初始化之后 */
    fall_detect_init();

    /* 告警事件队列：断网期间的告警先攒在 RAM 里，重连后补报到云端。
     * 必须在主循环之前初始化，否则第一拍的翻转检测会写进未初始化的队列。 */
    alarm_q_init();

    /* 蜂鸣器自检：响 200ms，能听到说明 PWM5_M0 通路正常 */
    beep_beep(200);

    /* RGB 自检：红 → 绿 → 蓝 各亮 150ms，三色都对说明三路 PWM 通路正常 */
    light_set_rgb(255, 0, 0);
    LOS_Msleep(150);
    light_set_rgb(0, 255, 0);
    LOS_Msleep(150);
    light_set_rgb(0, 0, 255);
    LOS_Msleep(150);
    light_off();

    /* 与原厂 c1_gas_sensor 例程一致：上电 1s 后在干净空气中校准 R0 */
    LOS_Msleep(1000);
    mq2_ppm_calibration();

    // lcd_load_ui();
    lcd_show_ui();

    while(1)
    {
        event_info_t event_info = {0};
        //等待事件触发,如有触发,则立即处理对应事件,如未等到,则执行默认的代码逻辑,更新屏幕
        /* 刷新节奏按页区分：
         *   首页闪烁   → 400ms，让红绿交替看得见
         *   跌倒询问中 → 500ms，需要按固定间隔重播语音，节拍必须跟着紧
         *   跌倒告警中 → 500ms，同上（要循环播「救命」）
         *   K3 求助中  → 500ms，同上（「救命」与跌倒共用）
         *   加速度页   → 500ms，加速度变化快，3s 刷一次会显得读数迟钝
         *   其它页     → 3000ms，省刷屏开销 */
        int wait_ms = 400;
        if (!smart_home_flash_active())
        {
            /* manual 也要收紧节拍：K3 求助期间同样在循环播「救命」，
             * 若按其它页的 3s 节拍走，2.5s 的间隔会被拖成 3s，听感忽快忽慢。
             * 温度/可燃气超标同理：那两条要按 ENV_ALARM_VOICE_MS(5s) 循环播警示语，
             * 3s 一拍的节拍会被量化成 6s，听起来忽快忽慢、像卡住。 */
            if ((g_fall_ask_end != 0) || g_fall_alarm_active ||
                smart_home_get_manual_alarm() || g_env_urgent)
            {
                wait_ms = 500;      /* 上一拍仍处于询问 / 跌倒告警 / 手动求助 / 环境紧急态 */
            }
            else
            {
                /* 门开着时也要收紧到 500ms：昏迷判定靠 PIR 的瞬时触发，
                 * 3 秒一采会漏掉只有 1~2 秒的活动，把"走动过"误判成"没动"。
                 * 用 door_is_open() 而不是局部变量 door_open —— 后者声明在
                 * 采样段，比这里晚，取的是上一拍的稳定值，正好够用。 */
                wait_ms = ((smart_home_get_page() == 2) || door_is_open()) ? 500 : 3000;
            }
        }
        int ret = smart_home_event_wait(&event_info, wait_ms);
        if(ret == LOS_OK){
            //收到指令
            printf("event recv %d ,%d\n",event_info.event,event_info.data.iot_data);
            switch (event_info.event)
            {
                case event_key_press:
                    /* K3（KEY_UP）在现场撤销跌倒：告警期和语音询问期都算。
                     * 询问期间按下 = 老人表示"我没事"，直接中止，**不报警也不上报**。
                     * 需求文档 §8.5：撤销权归现场/老人，App 内不设撤销入口。 */
                    if ((event_info.data.key_no == KEY_UP) &&
                        (g_fall_alarm_active || (g_fall_ask_end != 0)))
                    {
                        g_fall_alarm_active = false;
                        g_fall_ask_end = 0;
                        /* 昏迷冷却窗从「解除这一刻」重新计时，而不是从「上次问」算。
                         * 否则告警已经响过 10 分钟以上才按 K3 的话，
                         * 下一拍就会发现冷却已过、立刻再问一遍 —— 老人刚说"我没事"，
                         * 紧接着又被问一句，会被当成按键没生效。 */
                        g_coma_last_fire_tick = (UINT32)LOS_TickCountGet();
                        /* 若此刻手动求助也开着，一并停掉：否则蜂鸣器还在为求助响，
                         * 现场会以为"按了没反应"。一次按键把声光彻底停干净。 */
                        smart_home_clear_manual_alarm();
                        printf("fall: cleared by K3 (alarm/ask both stopped)\n");
                        break;
                    }
                    smart_home_key_process(event_info.data.key_no);

                    break;
                case event_iot_cmd:
                    smart_home_iot_cmd_process(event_info.data.iot_data);
                    break;
                case event_su03t:
                    smart_home_su03t_cmd_process(event_info.data.su03t_data);
                    break;
               default:break;
            }

        }

        double temp,humi,lum;

        sht30_read_data(&temp,&humi);
        bh1750_read_data(&lum);

        /* 开局那次校准没成功（ADC4 读到 0V 等）就每拍补一次，成功即停 */
        if (!mq2_is_calibrated())
        {
            mq2_ppm_calibration();
        }
        double gas_ppm = mq2_is_calibrated() ? get_mq2_ppm() : -1.0;
        bool presence = pir_read_active();

        /* 门窗磁：door_poll 内部已做多采样 + 状态消抖，这里直接拿稳定状态。
         * 主循环一拍 400~3000ms，远长于触点抖动，所以门开/关不会在屏上闪。 */
        bool door_open = door_poll();

        /* MPU6050 三轴加速度（±16g）。用放大 100 倍的整数打印，避免浮点 printf 吃栈。
         * 静止平放时应该有一个轴接近 ±100（即 ±1g），另两轴接近 0。 */
        float ax = 0.0f;
        float ay = 0.0f;
        float az = 0.0f;
        float acc_mag = -1.0f;      /* <0 表示读取失败，屏上显示 -- */
        if (mpu6050_read_accel_g(&ax, &ay, &az) == 0)
        {
            /* 屏上只放得下一个数，用合加速度模值：静止≈1.0g，剧烈碰撞会冲到 2g 以上 */
            acc_mag = sqrtf(ax * ax + ay * ay + az * az);
            printf("acc: x=%d y=%d z=%d mag=%d (g*100)\n",
                   (int)(ax * 100), (int)(ay * 100), (int)(az * 100), (int)(acc_mag * 100));
        }

        lcd_set_illumination(lum);
        lcd_set_temperature(temp);
        lcd_set_humidity(humi);
        lcd_set_gas(gas_ppm);
        lcd_set_accel(ax, ay, az, acc_mag);
        lcd_set_presence(presence);
        lcd_set_door(door_open);

        /* 阈值判定：温度 / 湿度 / 可燃气，任一超标即告警。
         * 光照不参与——光照的阈值语义是"太暗"，方向与"超标"相反。
         * 可燃气未校准时 gas_ppm < 0，不参与判断，免得冷机误报。
         * 温度要判两端：高了是着火/中暑，低了是暖气坏了/窗户没关。
         * 低温这侧更隐蔽——老人冷到一定程度不会喊冷，反而会犯困。 */
        /* 阈值取运行时变量（g_*），云端可改；低温门限保持编译期 0℃ 不开放 */
        bool alarm_temp_hi = (temp > g_temp_alarm_c);
        bool alarm_temp_lo = (temp < TEMP_ALARM_LOW_C);
        bool alarm_temp    = alarm_temp_hi || alarm_temp_lo;
        bool alarm_humi = (humi > g_humi_alarm_pct);
        bool alarm_gas  = (gas_ppm >= 0 && gas_ppm >= g_gas_alarm_ppm);
        bool manual     = smart_home_get_manual_alarm();   /* K3 手动报警 */
        bool any_alarm  = alarm_temp || alarm_humi || alarm_gas || manual;

        /* ---- FR-2.5 / FR-2.6 跌倒：先问 7 秒，问不出结果再报警 ----
         * t=0      判出三阶段 → 进询问窗口，语音反复播「您是否需要帮助」，
         *                     这段时间**不声光、不上云**（云端 fallStatus 仍是 OFF）
         * t=0~7s   按 FALL_ASK_INTERVAL_MS 重播同一条词条（模块不支持循环播放）
         * t=7s     窗口结束 → 停播报，进告警：红灯常亮 + 蜂鸣持续 + fallStatus=ON
         * 全程按 K3 可立刻中止（含询问期间）；中止则不报警、不上报。
         * 告警本身是锁存的，不会自己停（需求文档 §8.5：撤销权归现场）。 */
        UINT32 now_tick = (UINT32)LOS_TickCountGet();   /* 返回 UINT64，本板 1 tick = 1ms，32 位够用 49 天 */

        /* ---- 门开昏迷判定（FR-2.5 补充规则）----
         * 条件：门磁为「开」+ PIR 电平连续 DOOR_COMA_MS(20s) 没有变化
         *       + 当前处于 08:00~12:00 或 14:00~22:00。
         *
         * 「没有变化」指的是 PIR 输出电平一次都没翻转（高↔低都算变化），
         * 不是"没检测到人"。两种极端都会触发：
         *   ① 一直为低 —— 20 秒没有任何人经过，最常见；
         *   ② 一直为高 —— 模块被人/物挡住卡在高电平（故障态），也该报。
         * ⚠️ 若 PIR 模块跳线在 H（可重复触发），人一直动会让它一直保持高电平、
         *    反而"没有变化"，20 秒后误报。现场请把跳线设成 L（不可重复触发），
         *    或者把 DOOR_COMA_MS 调大。
         *
         * 流程与跌倒完全一致：先语音问 7 秒（不声光、不上云），
         * 7 秒内按 K3 = 我没事，直接中止；没按 → 进正式告警：
         * 红灯常亮 + 蜂鸣持续 + 循环播「救命」+ fallStatus=ON + 告警事件入队。
         * 复用的是跌倒那套 g_fall_ask_end / g_fall_alarm_active，
         * 不另开标志——否则声光、语音、上报、K3 解除四处都要各加一遍判断，
         * 漏一处就会出现"灯亮了但云端没告警"这种半截状态。 */
        /* PIR 电平变化跟踪：记下最近一次翻转的时刻 */
        if (presence != g_pir_last)
        {
            g_pir_last        = presence;
            g_pir_change_tick = now_tick;
        }
        else if (g_pir_change_tick == 0)
        {
            /* 上电后第一次进来：以此刻为起点开始计时 */
            g_pir_change_tick = now_tick;
        }

        /* 门磁两个沿的处理（必须放在算 coma_window 之前）：
         *   门关上     → 昏迷判定整体复位，下次开门重新武装，不用等 10 分钟；
         *   门由关到开 → 把「没活动」的计时起点挪到开门这一刻。
         *                否则门关着的那段时间也被算进 20 秒窗口，
         *                一开门就立刻满足条件 —— 人还没进门，语音就开口问了。 */
        if (!door_open)
        {
            g_coma_last_fire_tick = 0;
        }
        else if (!g_door_last)
        {
            g_pir_change_tick = now_tick;
        }
        g_door_last = door_open;

        /* 是否武装：门开着 + PIR 20 秒没翻转 + 在 08:00~12:00 / 14:00~22:00 内。
         * 未校时走 coma_in_time_window() 的 fail-open 分支，只提示一次 */
        bool coma_window = false;
        if (door_open && ((UINT32)(now_tick - g_pir_change_tick) >= DOOR_COMA_MS))
        {
            coma_window = coma_in_time_window();

            static bool coma_time_warned = false;
            if (!coma_time_warned && (drv_time_valid() == 0))
            {
                coma_time_warned = true;
                printf("coma: time not synced -> 忽略时段豁免(12:00~14:00/夜间), 全天判定\n");
            }
        }

        /* 冷却窗：本段开门还没问过，或距离上次问已满 COMA_RETRIGGER_MS(10 分钟)。
         * 这就是"只报一次"的修复点 —— 到点后允许再问一轮，
         * 否则现场解除之后即使人一直不动，设备也会永远沉默。 */
        bool coma_armed = (g_coma_last_fire_tick == 0) ||
                          ((UINT32)(now_tick - g_coma_last_fire_tick) >= COMA_RETRIGGER_MS);

        /* 已经在询问中（跌倒或本次昏迷）就不再插一次，免得两条词条互相打断 */
        if (coma_window && coma_armed && (g_fall_ask_end == 0) &&
            !g_fall_alarm_active && !manual)
        {
            bool coma_retrigger = (g_coma_last_fire_tick != 0);
            g_coma_last_fire_tick = now_tick;
            /* 与 fall 事件走同一套 7 秒询问：窗口结束仍没人按 K3 就转正式告警。
             * 减去一个间隔让本拍就播第一声。 */
            g_fall_ask_end  = now_tick + FALL_ASK_MS;
            g_last_ask_tick = now_tick - FALL_ASK_INTERVAL_MS;
            printf("coma: door OPEN + PIR unchanged %dms -> ASK start (%dms)%s\n",
                   DOOR_COMA_MS, FALL_ASK_MS,
                   coma_retrigger ? " [10min retrigger]" : "");
        }

        if (fall_take_event())
        {
            g_fall_alarm_count++;

            if (g_fall_alarm_active || manual)
            {
                /* 两种情况都不该再问一遍，直接进告警并续播「救命」：
                 *   ① 已在跌倒告警中又判出一次（fall 线程的冷却期过后可能再次触发）
                 *   ② 老人已经按了 K3 手动求助 —— 此时「救命」正在播，
                 *      再插一句「您是否需要帮助」两条词条会互相打断。
                 * 必须把 g_fall_alarm_active 置位：manual 只是求助开关，
                 * 跌倒这件事本身也要进告警态，否则云端 fallStatus 会一直是 OFF。 */
                g_fall_alarm_active = true;
                g_last_sos_tick = now_tick - FALL_SOS_INTERVAL_MS;   /* 本拍就喊 */
                printf("fall: event #%u while %s, skip ASK -> SOS\n",
                       g_fall_alarm_count,
                       manual ? "manual alarm on" : "ALARMING");
            }
            else
            {
                g_fall_ask_end = now_tick + FALL_ASK_MS;
                /* 减去一个间隔，让本拍就播第一声 */
                g_last_ask_tick = now_tick - FALL_ASK_INTERVAL_MS;
                printf("fall: ASK start #%u, %dms window, no alarm yet\n",
                       g_fall_alarm_count, FALL_ASK_MS);
            }
        }

        bool fall_asking = (g_fall_ask_end != 0) &&
                           ((INT32)(g_fall_ask_end - now_tick) > 0);

        if (fall_asking)
        {
            /* 按固定间隔重播，和主循环节拍解耦：页面刷新快慢都不影响播报节奏 */
            if ((UINT32)(now_tick - g_last_ask_tick) >= FALL_ASK_INTERVAL_MS)
            {
                su03t_play(voice_idx_fall_ask);
                g_last_ask_tick = now_tick;
            }
        }
        else if (g_fall_ask_end != 0)
        {
            /* 询问窗口结束、老人没按 K3 → 转正式告警（声光 + 上云 + 连续播「救命」） */
            g_fall_ask_end = 0;
            g_fall_alarm_active = true;
            g_last_sos_tick = now_tick - FALL_SOS_INTERVAL_MS;   /* 本拍就喊第一声 */
            printf("fall: ASK timeout -> ALARM ON (relay + cloud + SOS voice)\n");
        }

        bool fall_alarm = g_fall_alarm_active;

        /* 「救命」循环播报：跌倒告警 与 K3 手动求助 共用同一条词条。
         * K3 按下（false→true）的那一拍要立刻喊第一声，不能等下一个 2.5s 间隔——
         * 否则老人按了键却要愣半秒才出声，现场会以为按键没生效。 */
        static bool last_manual_state = false;
        if (manual && !last_manual_state)
        {
            g_last_sos_tick = now_tick - FALL_SOS_INTERVAL_MS;
            printf("manual: K3 alarm ON -> SOS voice start\n");
        }
        last_manual_state = manual;

        bool sos_active = fall_alarm || manual;
        if (sos_active &&
            ((UINT32)(now_tick - g_last_sos_tick) >= FALL_SOS_INTERVAL_MS))
        {
            su03t_play(voice_idx_fall_sos);
            g_last_sos_tick = now_tick;
        }

        /* 环境异常 = 仅传感器超阈值（温度/湿度/可燃气）。
         * K3 手动求助、跌倒都不计入——它们各有自己的语音，语义也不同。 */
        bool env_alarm = alarm_temp || alarm_humi || alarm_gas;

        /* 「环境异常」到底是哪一项超了，必须随事件一起上报。
         *
         * 以前只发 alarmType=env，云端只能拿设备影子去猜：属性上报 10 秒一次，
         * 峰值常落在两次上报之间（实测固件报 env 时云端读到的 gas 已从 655 回落到 11），
         * 猜不准就退化成笼统的「环境异常」，温度和可燃气都分不出来。
         *
         * 优先级与下面的语音分级保持一致：可燃气 > 温度 > 湿度。
         * 三项都没超时保持 NONE（此时 env_alarm 必为 false，不会入队）。 */
        uint8_t env_cause = EVT_CAUSE_NONE;
        if (alarm_gas)
        {
            env_cause = EVT_CAUSE_GAS;
        }
        else if (alarm_temp)
        {
            env_cause = EVT_CAUSE_TEMP;
        }
        else if (alarm_humi)
        {
            env_cause = EVT_CAUSE_HUMI;
        }

        /* 温度 / 可燃气超阈值属于"必须马上离开"的紧急态：
         * 红灯常亮 + 蜂鸣器持续鸣叫 + 每 ENV_ALARM_VOICE_MS 播一次警示语。
         * 存进全局供下一拍的 wait_ms 使用（原理同 g_fall_alarm_active）。 */
        g_env_urgent = (alarm_temp || alarm_gas);

        /* ---- 环境语音分级：可燃气 > 温度 > 湿度 ----
         * 三条词条共用同一个重播计时器，任意时刻只播一条：
         * 同时播会互相打断，听感像卡带，而且现场根本分不清是哪一项超标。
         * 排序理由：
         *   · 可燃气排第一 —— 中毒/爆炸风险，且 MQ-2 是广谱传感器，
         *     浓度上来往往意味着真的在漏气或已经起火，先喊它；
         *   · 温度排第二 —— 环境温度破 35℃ 多半是着火或中暑，
         *     但比"已经闻到味道"晚一步；
         *   · 湿度排最后 —— 只播「环境异常」，不需要立即离开的紧迫感。
         * 与跌倒/求助互斥：那两种优先级更高（§8.3 求助>跌倒>烟雾/燃气），
         * 语音正在播「救命」时再插一句环境提示会把人搞混，也会把词条打断。 */
        int env_voice = -1;
        if (alarm_gas)
        {
            env_voice = (int)voice_idx_gas_alarm;
        }
        else if (alarm_temp)
        {
            /* 高温与低温共用这一条「温度异常请立即离开」。
             * 低温时"请立即离开"听着不贴切（该做的是加衣、查暖气），
             * 但好处是**不用改平台配置**：现成词条直接能播，演示不会哑掉。
             * 若要更准，可在 smartpi.cn 加一条 14「温度过低请注意保暖」，
             * 在 su_03t.h 里补 voice_idx_temp_low = 14，然后这里改成
             *   env_voice = alarm_temp_lo ? voice_idx_temp_low : voice_idx_temp_alarm;
             * 注意参考词条必须先烧进模块固件，否则低温时会一点声音都没有。 */
            env_voice = (int)voice_idx_temp_alarm;
        }
        else if (alarm_humi)
        {
            env_voice = (int)voice_idx_env_abnormal;
        }

        /* 词条换了（含"从无到有"）就让计时立刻到期，
         * 否则从温度切到可燃气还得再干等 5 秒才喊危险的那条。 */
        static int last_env_voice = -1;
        if (env_voice != last_env_voice)
        {
            g_last_env_tick = now_tick - ENV_ALARM_VOICE_MS;
            last_env_voice  = env_voice;
        }

        if ((env_voice < 0) || manual || fall_alarm)
        {
            /* 没有环境异常，或被更高优先级压住：把计时推到"已到期"，
             * 恢复的下一拍立刻播第一条，不用再等一个周期。 */
            g_last_env_tick = now_tick - ENV_ALARM_VOICE_MS;
        }
        else if ((UINT32)(now_tick - g_last_env_tick) >= ENV_ALARM_VOICE_MS)
        {
            su03t_play((unsigned char)env_voice);
            g_last_env_tick = now_tick;
        }

        /* 把环境是否异常告诉 UI：驱动老人首页（第 1 页）的「环境正常/异常」
         * 与红绿闪烁。 */
        lcd_set_env_abnormal(env_alarm);

        /* ---- 告警事件入队（断网补报的数据源）----
         * 三路告警各自检测上下沿。这里刻意【总是入队】，而不是"只在断网时入队"：
         * 断网瞬间 mqtt_is_connected() 还会返回 1（TCP 要等 keepalive 超时才翻转），
         * 那一拍的 publish 注定失败，只在断网时入队就会把它漏掉。
         * 在线时入队后下一拍就被下面的补报逻辑发掉，队列基本常空。 */
        static bool last_evt_fall = false;
        static bool last_evt_k3   = false;
        static bool last_evt_env  = false;

        if (fall_alarm != last_evt_fall)
        {
            alarm_q_push(EVT_TYPE_FALL, fall_alarm, EVT_CAUSE_NONE);
            last_evt_fall = fall_alarm;
        }
        if (manual != last_evt_k3)
        {
            alarm_q_push(EVT_TYPE_K3, manual, EVT_CAUSE_NONE);
            last_evt_k3 = manual;
        }
        if (env_alarm != last_evt_env)
        {
            /* 解除时也带上原因：云端按 cause 才知道该关哪一条
             *（同一次 env 可能先被记成温度、后来又改判成可燃气）。 */
            alarm_q_push(EVT_TYPE_ENV, env_alarm, env_cause);
            last_evt_env = env_alarm;
        }

        /* ---- 补报：每拍最多发一条 ----
         * 不一次发完的理由：弱网下一次 publish 可能阻塞几百毫秒，
         * 连发 N 条会把刷屏和按键响应一起拖死。一拍一条，几秒内就追平了。 */
        if (mqtt_is_connected() && (alarm_q_count() > 0))
        {
            alarm_evt_t evt;

            if (alarm_q_peek(&evt))
            {
                char evt_time[20] = {0};

                /* 没校上时就不带 event_time：宁可让平台用接收时间兜底，
                 * 也别填一个算错的时间戳污染历史数据。
                 * 队列里已经存了事件发生时的绝对 epoch（入队时校过时才有），
                 * 所以补报几十天前的事件也不会把时间算成"现在"。 */
                if (alarm_q_event_time(&evt, evt_time, sizeof(evt_time)) != 0)
                {
                    evt_time[0] = 0;
                }

                /* 补报时也要把原因带上，否则断网期间的告警一到云端又变成「环境异常」 */
                if (send_alarm_event_to_mqtt(evt.type, evt.state, evt.seq, evt_time,
                                             evt_cause_str(evt.cause)) == 0)
                {
                    alarm_q_pop();

                    if (evt_time[0] != 0)
                    {
                        printf("evt: flushed type=%d state=%d seq=%d at %s (left %d)\n",
                               evt.type, evt.state, (int)evt.seq, evt_time, alarm_q_count());
                    }
                    else
                    {
                        printf("evt: flushed type=%d state=%d seq=%d (no time sync, left %d)\n",
                               evt.type, evt.state, (int)evt.seq, alarm_q_count());
                    }
                }
                /* 发送失败就留在队首，下一拍自动重试 */
            }
        }

        /* 声光告警：
         *   手动报警（K3） → 红灯 + 蜂鸣器持续鸣叫，直到再按一次 K3 关闭
         *   跌倒（FR-2.5） → **先语音问 7 秒（不声光）**，7 秒后才红灯 + 持续鸣叫
         *                    + 循环播「救命」，锁定，只有按 K3 才解除
         *   温度/可燃气超标 → 红灯 + 蜂鸣器**持续**鸣叫 + 一直播警示语
         *   湿度超标        → 红灯 + 每拍鸣 300ms（不催人离开，留个断续的提示音）
         *   全部正常        → 绿灯常亮 + 静音
         * 温度/可燃气从"每拍嘀一声"改成"持续响"，是因为这两项要求老人
         * 立刻离开房间：断续的嘀嘀声容易被当成普通的提示音忽略掉，
         * 而连续长鸣和求助/跌倒是同一个声响级别，家里其他人一听就知道出事了。
         * light_set_rgb 内部做了去重，颜色不变不会重复写 PWM。 */
        if (manual || fall_alarm)
        {
            light_set_rgb(255, 0, 0);
            beep_on();
        }
        else if (alarm_temp || alarm_gas)
        {
            light_set_rgb(255, 0, 0);
            beep_on();
        }
        else if (alarm_humi)
        {
            light_set_rgb(255, 0, 0);
            beep_beep(300);
        }
        else
        {
            light_set_rgb(0, 255, 0);
            beep_off();
        }

        /* 告警状态翻转时打一行日志，方便现场定位是哪一项触发的（整数打印，省栈）。
         * 温度拆成 hi / lo 两个标志打印：只看到一个 t=1 无法判断是热还是冷，
         * 现场调门限时会白折腾一遍。 */
        static bool last_alarm = false;
        if (any_alarm != last_alarm)
        {
            printf("alarm %s: T=%d H=%d G=%d (tHi=%d tLo=%d humi=%d gas=%d manual=%d)\n",
                   any_alarm ? "ON" : "OFF",
                   (int)(temp * 10), (int)(humi * 10), (int)gas_ppm,
                   alarm_temp_hi, alarm_temp_lo, alarm_humi, alarm_gas, manual);
            last_alarm = any_alarm;
        }

        if (mqtt_is_connected()) 
        {
            /* 上报按【时间】限流（MQTT_PERIOD_MS = 10s），不再按循环拍数：
             * 加速度页把刷新收紧到 500ms 后，若仍按「每 5 拍一次」，
             * 上报会从 15s 掉到 2.5s，白白刷云平台和流量。
             * 例外：状态翻转的那一拍必须立即发，否则会被 10s 限流整段吞掉：
             *   fallStatus —— 告警开始/结束
             *   k3Status   —— K3 按下/松开，老人按了键云端要立刻看到
             *   doorStatus —— 门开/门关，等 10 秒才上报就失去意义了 */
            static UINT32 last_mqtt_tick = 0;
            static bool last_fall_sent = false;
            static bool last_k3_sent = false;
            static bool last_door_sent = false;
            bool fall_changed = (fall_alarm != last_fall_sent);
            bool k3_changed   = (manual != last_k3_sent);
            /* 门窗翻转也要立刻发。开门/关门是离散事件，被 10s 限流压住的话，
             * 云端看到的"门开了"可能比实际晚 10 秒，看历史曲线根本对不上。 */
            bool door_changed = (door_open != last_door_sent);
            bool mqtt_due = ((UINT32)(now_tick - last_mqtt_tick) >= MQTT_PERIOD_MS);
            if (mqtt_due || fall_changed || k3_changed || door_changed)
            {
                // 发送iot数据
                iot_data.illumination = lum;
                iot_data.temperature = temp;
                iot_data.humidity = humi;
                iot_data.gas_ppm = (gas_ppm < 0) ? 0 : gas_ppm;
                iot_data.presence = presence;
                /* 加速度按 0.01g 取整再上报：float 直接转 double 会带出
                 * 0.0199999995529652 这种二进制浮点尾巴，而 cJSON 用 %1.15g 输出，
                 * 云端历史里就全是噪声。acc_mag 的 -1 哨兵原样保留，让 iot.c 跳过整组。 */
                iot_data.accel_x = (double)((int)(ax * 100.0f)) / 100.0;
                iot_data.accel_y = (double)((int)(ay * 100.0f)) / 100.0;
                iot_data.accel_z = (double)((int)(az * 100.0f)) / 100.0;
                iot_data.accel_mag = (acc_mag < 0.0f) ? -1.0
                                    : (double)((int)(acc_mag * 100.0f)) / 100.0;
                iot_data.fall_active = fall_alarm;
                /* K3 手动求助状态：用本拍已读到的 manual，而不是再调一次 getter，
                 * 保证上报值与这一拍的声光判定严格一致（中间不会再被按键改掉） */
                iot_data.k3_state = manual;
                /* 门窗磁：door_poll() 已经做过 6ms 多采样 + 连续两拍确认，
                 * 这里直接上报消抖后的稳定值，不要把原始电平传上去 */
                iot_data.door_open = door_open;
                send_msg_to_mqtt(&iot_data);
                last_fall_sent = fall_alarm;
                last_k3_sent   = manual;
                last_door_sent = door_open;
                last_mqtt_tick = now_tick;
            }

            lcd_set_network_state(true);
        }else{  
            lcd_set_network_state(false);
        }

        lcd_show_ui();
    }
}

/***************************************************************
 * 函数名称: device_read_thraed
 * 说    明: 设备读取线程
 * 参    数: 无
 * 返 回 值: 无
 ***************************************************************/
// void device_read_thraed(void *arg)
// {
//     double read_data[3] = {0};

//     i2c_dev_init();

//     while(1)
//     {
//         bh1750_read_data(&read_data[0]);
//         sht30_read_data(&read_data[1]);
//         LOS_QueueWrite(m_msg_queue, (void *)&read_data, sizeof(read_data), LOS_WAIT_FOREVER);
//         LOS_QueueWrite(m_su03_msg_queue, (void *)&read_data, sizeof(read_data), LOS_WAIT_FOREVER);
//         LOS_Msleep(500);
//     }
// }

/***************************************************************
 * 函数名称: iot_smart_home_example
 * 说    明: 开机自启动调用函数
 * 参    数: 无
 * 返 回 值: 无
 ***************************************************************/
void iot_smart_home_example()
{
    unsigned int thread_id_1;
    unsigned int thread_id_2;
    unsigned int thread_id_3;
    unsigned int thread_id_4;
    TSK_INIT_PARAM_S task_1 = {0};
    TSK_INIT_PARAM_S task_2 = {0};
    TSK_INIT_PARAM_S task_3 = {0};
    TSK_INIT_PARAM_S task_4 = {0};
    unsigned int ret = LOS_OK;
    
    smart_home_event_init();
    
    // ret = LOS_QueueCreate("su03_queue", MSG_QUEUE_LENGTH, &m_su03_msg_queue, 0, BUFFER_LEN);
    // if (ret != LOS_OK)
    // {
    //     printf("Falied to create Message Queue ret:0x%x\n", ret);
    //     return;
    // }

    task_1.pfnTaskEntry = (TSK_ENTRY_FUNC)smart_home_thread;
    /* 主线程要做 I2C/SPI 刷屏 + 浮点 sprintf + powf 校准，原厂 2048 会栈溢出（实测会崩），
     * 这里放到 8192（约 4 倍余量）。 */
    task_1.uwStackSize = 8192;
    task_1.pcName = "smart home thread";
    task_1.usTaskPrio = 24;
    
    ret = LOS_TaskCreate(&thread_id_1, &task_1);
    if (ret != LOS_OK)
    {
        printf("Falied to create task ret:0x%x\n", ret);
        return;
    }

    task_2.pfnTaskEntry = (TSK_ENTRY_FUNC)adc_key_thread;
    task_2.uwStackSize = 2048;
    task_2.pcName = "key thread";
    task_2.usTaskPrio = 24;
    ret = LOS_TaskCreate(&thread_id_2, &task_2);
    if (ret != LOS_OK)
    {
        printf("Falied to create task ret:0x%x\n", ret);
        return;
    }

    task_3.pfnTaskEntry = (TSK_ENTRY_FUNC)iot_thread;
    task_3.uwStackSize = 20480*5;
    task_3.pcName = "iot thread";
    task_3.usTaskPrio = 24;
    ret = LOS_TaskCreate(&thread_id_3, &task_3);
    if (ret != LOS_OK)
    {
        printf("Falied to create task ret:0x%x\n", ret);
        return;
    }

    /* 配网服务：等 IP → 起 HTTP 配置页 → 写 NFC 标签。
     * 优先级 25 比主线程(24)低一级，网络就绪前不会抢刷屏的 CPU。 */
    task_4.pfnTaskEntry = (TSK_ENTRY_FUNC)cfg_service_thread;
    task_4.uwStackSize = 8192;
    task_4.pcName = "cfg service";
    task_4.usTaskPrio = 25;
    ret = LOS_TaskCreate(&thread_id_4, &task_4);
    if (ret != LOS_OK)
    {
        printf("Falied to create task ret:0x%x\n", ret);
        return;
    }

    /* ⑤ 校时：内部再起一个线程，联网后向 NTP 校时，给首页右下角的时间用。
     *    板子没有掉电保持的 RTC，没校时成功前首页不显示时间。 */
    drv_time_start();
}

APP_FEATURE_INIT(iot_smart_home_example);
