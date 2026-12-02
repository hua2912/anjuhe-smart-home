/*
 * Copyright (c) 2026 安居鹤
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * 极简 HTTP 配网服务
 * ------------------------------------------------------------------
 * 为什么不用 SDK 自带的 httpd：
 *   third_party/lwip 下只有 lwipopts.h，没有 apps/httpd。
 *   但 LWIP_SOCKET=1，直接拿 socket API 写一个够用的就 300 行。
 *
 * 为什么不分块、不用 %s 拼整页：
 *   页面里 CSS 有 "100%" 这种百分号，用 snprintf 拼要逐个转义，
 *   所以整页拆成「静态片段 + 转义后的 SSID」若干段，先算总长写
 *   Content-Length，再分段 send。既没有格式串坑，也不需要大缓冲。
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ohos_init.h"
#include "cmsis_os.h"
#include "los_task.h"
#include "config_network.h"
#include "lwip/tcp.h"
#include "lwip/ip_addr.h"
#include "iot_identity.h"   /* 设备云身份：页面上显示/修改 device_id 与 secret */
#include "lwip/priv/tcp_priv.h"
#include "lwip/stats.h"
#include "lwip/inet_chksum.h"
#include "reset.h"

#include "cfg_httpd.h"
#include "wifi_cfg.h"

#define CFG_HTTP_PORT       80
#define CFG_HTTP_BUF_LEN    1400    /* 请求缓冲：手机浏览器头部较长，留足余量 */
#define CFG_HTTP_BACKLOG    4
#define CFG_HTTP_STACK      8192

/* 请求缓冲放静态区，不占线程栈（原厂 2048 栈被浮点 printf 打爆过一次） */
static char s_req[CFG_HTTP_BUF_LEN];
static char s_cur_ssid[WIFI_CFG_MAX_LEN + 1];
static char s_cur_pwd[WIFI_CFG_MAX_LEN + 1];

/* 配网验证期间置 1：handle_save 正在实测新 WiFi 连通性，
 * 让 iot_thread 暂时不要重连，避免两个线程抢 WiFi。声明见 cfg_httpd.h。 */
int g_cfg_testing = 0;

/* 上次配网保存的结果：0 无 / 1 成功 / 2 失败。失败时配置页顶部显示回退横幅，
 * 这样即使用户在验证期间被断网（设备切网测试会临时掉线），刷新页面也能看到结果。 */
#define CFG_RESULT_NONE 0
#define CFG_RESULT_OK   1
#define CFG_RESULT_FAIL 2
int g_cfg_last_result = CFG_RESULT_NONE;
static char s_last_ssid[WIFI_CFG_MAX_LEN + 1];

/* ------------------------------------------------------------------
 * 「待验证配置」与「执行者」分离（2026-11-13，根治配网偶发死机）
 *
 * 旧做法是在 HTTP 线程里直接 SetWifiModeOff/On 做连通性验证。问题在于：
 *   · 这条线程手里正握着一个 TCP client socket；
 *   · MQTT 线程此时可能正阻塞在 MQTTYield(&client, 5000) 里收发数据；
 *   · SetWifiModeOff 会把 lwIP 的 netif 拆掉，两边的 socket 底层 pcb 同时失效。
 * 谁在那一刻碰到 socket，谁就踩野指针 → HardFault（表现为"配网有时死机"）。
 * g_cfg_testing 拦不住，因为它的检查点在 MQTTYield 之后，窗口长达 5 秒。
 *
 * 现在拆成两步：
 *   ① handle_save 只做校验 + 把配置登记到下面这组变量 + 立刻回页面；
 *   ② cfg_apply_thread 在「MQTT 线程已停手」之后，才真正关网、重连、验证。
 * HTTP 线程从此不再拥有 WiFi 的生命周期。
 * ------------------------------------------------------------------ */
static char s_pend_ssid[WIFI_CFG_MAX_LEN];
static char s_pend_pwd[WIFI_CFG_MAX_LEN];
static char s_pend_devid[IOT_DEVID_MAX];
static char s_pend_secret[65];
static int  s_pend_devid_changed = 0;
static volatile int s_pend_ready = 0;   /* 1 = 有一组配置等着验证 */

/* 验证线程参数：局部约 600B，栈给 4096 足够；
 * 优先级 24 高于 HTTP(25)，一旦要动手关网不会被刷页面的请求拖住。 */
#define CFG_APPLY_STACK     4096
#define CFG_APPLY_PRIO      24

/* ------------------------------------------------------------------
 * 页面片段。片段里出现 % 是 CSS 的 100%，因为是原样 send 出去，
 * 不经过 snprintf，所以不需要转义。
 * ------------------------------------------------------------------ */
static const char *PAGE_P1 =
    "<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">"
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
    "<title>安居鹤 · WiFi 配置</title><style>"
    "*{box-sizing:border-box}"
    "body{margin:0;padding:26px 16px 40px;background:#f6f7f5;color:#1c1f23;"
    "font:15px/1.6 -apple-system,BlinkMacSystemFont,\"PingFang SC\",\"Microsoft YaHei\",sans-serif}"
    ".card{max-width:440px;margin:0 auto;background:#fff;border-radius:16px;"
    "padding:24px 20px;box-shadow:0 2px 14px rgba(0,0,0,.07)}"
    "h1{margin:0 0 4px;font-size:19px}"
    ".sub{margin:0 0 18px;color:#6b7280;font-size:13px}"
    ".banner{background:#fdecea;color:#b91c1c;border-radius:10px;padding:10px 12px;"
    "font-size:13px;line-height:1.6;margin-bottom:16px}"
    ".cur{background:#f2f6f4;border-radius:10px;padding:10px 12px;font-size:13px;margin-bottom:6px}"
    ".cur b{color:#2f6f5e}"
    "label{display:block;margin:16px 0 6px;color:#6b7280;font-size:13px}"
    "input{width:100%;padding:12px;font-size:16px;border:1px solid #e5e7eb;"
    "border-radius:10px;outline:none}"
    "input:focus{border-color:#2f6f5e}"
    "button{width:100%;margin-top:22px;padding:14px;font-size:16px;border:0;"
    "border-radius:10px;background:#2f6f5e;color:#fff}"
    ".tip{margin-top:16px;color:#9ca3af;font-size:12px;line-height:1.7}"
    "</style></head><body><div class=\"card\">";

static const char *PAGE_P1B =
    "<h1>安居鹤 · WiFi 配置</h1>"
    "<p class=\"sub\">修改设备连接的路由器，保存后自动重启</p>"
    "<div class=\"cur\">当前连接：<b>";

static const char *PAGE_P2 =
    "</b></div><form method=\"post\" action=\"/save\" autocomplete=\"off\">"
    "<label>WiFi 名称（SSID）</label>"
    "<input name=\"ssid\" value=\"";

/* P3 是纯静态串：设备 ID 不再回显当前值（用户要求去掉），
 * 所以不必再像早期版本那样拆成 P3A + 动态 devid + P3B 三段拼接。 */
static const char *PAGE_P3 =
    "\" maxlength=\"31\" autocomplete=\"off\" required>"
    "<label>WiFi 密码</label>"
    "<input name=\"pwd\" type=\"password\" maxlength=\"31\" "
    "autocomplete=\"new-password\" placeholder=\"留空 = 用设备里已保存的密码\">"
    "<label>设备 ID（华为云设备标识，留空表示不修改）</label>"
    "<input name=\"devid\" maxlength=\"62\" autocomplete=\"off\" placeholder=\"留空表示不修改\">"
    "<label>设备密钥（留空表示不修改）</label>"
    "<input name=\"secret\" type=\"password\" maxlength=\"64\" "
    "autocomplete=\"new-password\" placeholder=\"留空表示不修改\">"
    "<button type=\"submit\">保存并重启</button></form>"
    "<p class=\"tip\">只想换 WiFi 时，密码留空即用设备里已保存的密码；"
    "身份两栏也留空，设备身份不会变。</p>"
    "<p class=\"tip\">保存时设备会先测试新 WiFi 能否连上：连不上会自动回退原配置，"
    "也可用 K4 键清空配置恢复默认，请放心修改。</p>"
    "<p class=\"tip\">设备 ID / 密钥留空即保持当前不变。两台设备共用同一身份时，"
    "云端只会看到一台，数据会混在一起。</p>"
    "</div></body></html>";

/* 提交后立刻回的这个页面：此时 HTTP 连接还活着，必须先于关网发出，
 * 否则设备关 WiFi 做连通性测试时会掐断这条连接，手机永远收不到任何响应。
 *
 * 自动刷新的秒数是按最坏耗时算的：等 MQTT 停手（≤8s）+ 试连新网（≤15s）
 * + 落盘重启（0.8s）≈ 24s，留 1s 余量。早期是 16s，改成异步验证后会偏早，
 * 那时设备可能刚关网，刷新必然失败，用户会以为设备死了。 */
static const char *SAVE_TESTING_PAGE =
    "<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">"
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
    "<meta http-equiv=\"refresh\" content=\"25;url=/\">"
    "<title>安居鹤 · 验证中</title><style>"
    "body{margin:0;padding:40px 24px;background:#f6f7f5;color:#1c1f23;"
    "font:15px/1.6 -apple-system,BlinkMacSystemFont,\"PingFang SC\",sans-serif;text-align:center}"
    ".box{max-width:420px;margin:36px auto;background:#fff;border-radius:16px;padding:32px 24px;"
    "box-shadow:0 2px 14px rgba(0,0,0,.07)}"
    "h2{margin:0 0 10px;font-size:18px}.sub{color:#6b7280;font-size:13px}"
    "</style></head><body><div class=\"box\">"
    "<h2>配置已提交，正在验证</h2>"
    "<p class=\"sub\">设备正在等待联网模块停稳，然后测试新 WiFi 能否连上。"
    "验证通过会自动切换并重启；连不上会自动回退原配置。"
    "本页约 25 秒后自动返回结果，期间设备会短暂离线，属正常现象。</p>"
    "</div></body></html>";

/* ------------------------------------------------------------------
 * 工具函数
 * ------------------------------------------------------------------ */

/***************************************************************
 * 函数名称: http_send_all
 * 说    明: 保证把 len 字节全部发完（send 可能只发出一部分）
 * 参    数: fd：客户端 socket  data/len：数据与长度
 * 返 回 值: 实际发送字节数，失败 -1
 ***************************************************************/
static int http_send_all(int fd, const char *data, int len)
{
    int sent = 0;

    while (sent < len)
    {
        int n = send(fd, (char *)(data + sent), len - sent, 0);
        if (n <= 0)
        {
            return -1;
        }
        sent += n;
    }

    return sent;
}

/***************************************************************
 * 函数名称: http_send_header
 * 说    明: 发响应头（带 Content-Length，Connection: close）
 * 参    数: fd  status  body_len
 * 返 回 值: 0 成功，-1 失败
 ***************************************************************/
static int http_send_header(int fd, const char *status, int body_len)
{
    char head[192] = {0};
    int hl = snprintf(head, sizeof(head),
                      "HTTP/1.1 %s\r\n"
                      "Content-Type: text/html; charset=utf-8\r\n"
                      "Content-Length: %d\r\n"
                      "Connection: close\r\n"
                      "Cache-Control: no-store\r\n"
                      "\r\n",
                      status, body_len);

    if (hl <= 0)
    {
        return -1;
    }

    return http_send_all(fd, head, hl);
}

/***************************************************************
 * 函数名称: http_send_page
 * 说    明: 发一整页静态 HTML
 * 参    数: fd  status  html
 * 返 回 值: 0 成功，-1 失败
 ***************************************************************/
static int http_send_page(int fd, const char *status, const char *html)
{
    int len = (int)strlen(html);

    if (http_send_header(fd, status, len) < 0)
    {
        return -1;
    }

    return http_send_all(fd, html, len);
}

/***************************************************************
 * 函数名称: html_escape
 * 说    明: 把 SSID 里的 & < > " 转义，避免把页面结构写坏
 *           （SSID 是用户输入，直接拼进 HTML/属性值不安全）
 * 参    数: dst 输出  dst_len 输出大小  src 输入
 * 返 回 值: 无
 ***************************************************************/
static void html_escape(char *dst, int dst_len, const char *src)
{
    int i = 0;

    if (dst == NULL || dst_len <= 0)
    {
        return;
    }
    if (src == NULL)
    {
        dst[0] = 0;
        return;
    }

    while (*src && i < dst_len - 1)
    {
        const char *rep = NULL;

        switch (*src)
        {
            case '&':  rep = "&amp;";  break;
            case '<':  rep = "&lt;";   break;
            case '>':  rep = "&gt;";   break;
            case '"':  rep = "&quot;"; break;
            default:   break;
        }

        if (rep != NULL)
        {
            int rl = (int)strlen(rep);
            if (i + rl >= dst_len)
            {
                break;
            }
            memcpy(dst + i, rep, rl);
            i += rl;
        }
        else
        {
            dst[i++] = *src;
        }
        src++;
    }

    dst[i] = 0;
}

/***************************************************************
 * 函数名称: hex_val
 * 说    明: '%XX' 里的两位十六进制转数值
 * 参    数: c 字符
 * 返 回 值: 0~15，非法 -1
 ***************************************************************/
static int hex_val(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/***************************************************************
 * 函数名称: url_decode
 * 说    明: 表单 body 的百分号解码（含 '+' → 空格）
 *           手机输入中文热点名或特殊字符时必须解码，否则存进去的是乱码
 * 参    数: dst/dst_len 输出  src 输入  src_len 输入长度（不含结尾 0）
 * 返 回 值: 无
 ***************************************************************/
static void url_decode(char *dst, int dst_len, const char *src, int src_len)
{
    int i = 0;
    int j = 0;

    if (dst == NULL || dst_len <= 0)
    {
        return;
    }

    while (i < src_len && j < dst_len - 1)
    {
        if (src[i] == '%' && (i + 2) < src_len)
        {
            int hi = hex_val(src[i + 1]);
            int lo = hex_val(src[i + 2]);
            if (hi >= 0 && lo >= 0)
            {
                dst[j++] = (char)((hi << 4) | lo);
                i += 3;
                continue;
            }
        }

        if (src[i] == '+')
        {
            dst[j++] = ' ';
        }
        else
        {
            dst[j++] = src[i];
        }
        i++;
    }

    dst[j] = 0;
}

/***************************************************************
 * 函数名称: form_get
 * 说    明: 从 application/x-www-form-urlencoded 的 body 里取一个字段
 *           形如 ssid=abc&pwd=123，字段顺序不固定
 * 参    数: body/body_len 表单体  key 字段名  out/out_len 输出
 * 返 回 值: 1 找到，0 没有
 ***************************************************************/
static int form_get(const char *body, int body_len, const char *key, char *out, int out_len)
{
    int key_len = (int)strlen(key);
    int pos = 0;

    out[0] = 0;

    while (pos < body_len)
    {
        int name_end = pos;
        int val_start;
        int val_len;

        /* 找到当前字段的 '=' */
        while (name_end < body_len && body[name_end] != '=' && body[name_end] != '&')
        {
            name_end++;
        }

        /* 没有 '=' 说明这个字段无值，跳到下一个 */
        if (name_end >= body_len || body[name_end] == '&')
        {
            pos = name_end + 1;
            continue;
        }

        val_start = name_end + 1;
        val_len = val_start;
        while (val_len < body_len && body[val_len] != '&')
        {
            val_len++;
        }
        val_len -= val_start;

        if ((name_end - pos) == key_len && strncmp(body + pos, key, key_len) == 0)
        {
            url_decode(out, out_len, body + val_start, val_len);
            return 1;
        }

        pos = val_start + val_len + 1;
    }

    return 0;
}

/* ------------------------------------------------------------------
 * 页面与业务
 * ------------------------------------------------------------------ */

/***************************************************************
 * 函数名称: send_config_page
 * 说    明: 发配置页（当前 SSID 显示两次：说明区 + 输入框默认值）
 * 参    数: fd  ssid
 * 返 回 值: 0 成功，-1 失败
 ***************************************************************/
static int send_config_page(int fd, const char *ssid)
{
    char esc[WIFI_CFG_MAX_LEN * 6 + 1] = {0};
    char banner[WIFI_CFG_MAX_LEN * 6 + 160] = {0};
    int bl = 0;
    int p1 = (int)strlen(PAGE_P1);
    int p1b = (int)strlen(PAGE_P1B);
    int p2 = (int)strlen(PAGE_P2);
    int p3 = (int)strlen(PAGE_P3);
    int el;

    html_escape(esc, sizeof(esc), ssid);
    el = (int)strlen(esc);

    /* 上次保存失败：在表单上方插一条回退提示横幅 */
    if (g_cfg_last_result == CFG_RESULT_FAIL)
    {
        char b_esc[WIFI_CFG_MAX_LEN * 6 + 1] = {0};
        html_escape(b_esc, sizeof(b_esc), s_last_ssid);
        bl = snprintf(banner, sizeof(banner),
                      "<div class=\"banner\">上次保存失败：连接不上「%s」，已自动回退原配置，"
                      "请检查 SSID 或密码后重试。仍不行可按 K4 键重置。</div>", b_esc);
        if (bl < 0) bl = 0;
    }

    if (http_send_header(fd, "200 OK", p1 + bl + p1b + el + p2 + el + p3) < 0)
    {
        return -1;
    }

    if (http_send_all(fd, PAGE_P1, p1) < 0) return -1;
    if (bl > 0 && http_send_all(fd, banner, bl) < 0) return -1;
    if (http_send_all(fd, PAGE_P1B, p1b) < 0) return -1;
    if (http_send_all(fd, esc, el) < 0) return -1;
    if (http_send_all(fd, PAGE_P2, p2) < 0) return -1;
    if (http_send_all(fd, esc, el) < 0) return -1;
    if (http_send_all(fd, PAGE_P3, p3) < 0) return -1;

    return 0;
}

/***************************************************************
 * 函数名称: handle_save
 * 说    明: 处理 POST /save：先实测新账号能否连上网，连得上才落盘重启，
 *           连不上则回退到改动前能用的账号、配置不保存。这样错误的 WiFi
 *           永远不会写进 flash，从根上消除"输错就永久失联"的死锁。
 * 参    数: fd  body/body_len 表单体
 * 返 回 值: 无
 ***************************************************************/
static void handle_save(int fd, const char *body, int body_len)
{
    char ssid[WIFI_CFG_MAX_LEN] = {0};
    unsigned char pwd_buf[WIFI_CFG_MAX_LEN]  = {0};
    char devid_in[IOT_DEVID_MAX] = {0};
    char secret_in[65] = {0};
    int has_pwd = 0;
    int devid_changed = 0;

    if (!form_get(body, body_len, "ssid", ssid, sizeof(ssid)) || ssid[0] == 0)
    {
        http_send_page(fd, "400 Bad Request",
                       "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
                       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                       "</head><body style=\"font:15px/1.6 sans-serif;padding:32px\">"
                       "<h3>WiFi 名称不能为空</h3><p><a href=\"/\">返回</a></p>"
                       "</body></html>");
        return;
    }

    has_pwd = form_get(body, body_len, "pwd", (char *)pwd_buf, sizeof(pwd_buf));

    /* 设备云身份：留空表示"不修改"，与密码的处理保持一致。
     * 这里只取出，真正落盘要等 WiFi 连通性验证通过之后（见函数末尾）。 */
    form_get(body, body_len, "devid", devid_in, sizeof(devid_in));
    form_get(body, body_len, "secret", secret_in, sizeof(secret_in));

    /* 判断"用户到底有没有想换 ID"，不能只看 devid_in 是否非空。
     * 早期版本把当前 device_id 预填进 input 的 value，于是只改 WiFi 也会带上来，
     * 再撞上下面"换 ID 必须一起填密钥"的拦截 → 配网永远保存不成功。
     * 现在页面不再预填值（把当前 ID 写在 label 文案里），这里再用 strcmp 兜一层：
     * 原样提交当前 ID 等同于"没改"。 */
    devid_changed = (devid_in[0] != 0) &&
                    (strcmp(devid_in, iot_identity_devid()) != 0);

    /* 先在提交这一刻校验格式：不合法立刻返回，避免用户干等 15 秒 WiFi 验证
     * 之后才发现身份填错了（那时 WiFi 已经切过去，体验很差）。 */
    if (iot_identity_check(devid_in, secret_in) != 0)
    {
        http_send_page(fd, "400 Bad Request",
                       "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
                       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                       "</head><body style=\"font:15px/1.6 sans-serif;padding:32px\">"
                       "<h3>设备身份格式不对</h3>"
                       "<p>设备 ID：8~62 位，只能用字母、数字、下划线、连字符、点。<br>"
                       "设备密钥：8~64 位，把控制台「设备详情」里的密钥原样复制过来"
                       "（平台自动生成的 64 位、自定义的短密钥都行）。</p>"
                       "<p>不想改就留空。 <a href=\"/\">返回</a></p>"
                       "</body></html>");
        return;
    }

    /* 换设备 ID 必须同时给密钥：华为云的 device_id 与 secret 是一对，
     * 只改一半也能连上 TCP，但会被平台拒掉，日志里只有一句 MQTTConnect 返回
     * 非 0，非常难定位。宁可在提交时就拦住。
     * （反过来只填密钥是允许的 —— 相当于密钥重置，device_id 不变。） */
    if (devid_changed && (secret_in[0] == 0))
    {
        http_send_page(fd, "400 Bad Request",
                       "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
                       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                       "</head><body style=\"font:15px/1.6 sans-serif;padding:32px\">"
                       "<h3>换了设备 ID 就要一起填密钥</h3>"
                       "<p>华为云里每个设备 ID 都对应一个独立的密钥，只改一半会连不上。</p>"
                       "<p>请到 IoTDA 控制台「设备详情」复制该设备的密钥一起提交。"
                       "<a href=\"/\">返回</a></p>"
                       "</body></html>");
        return;
    }

    /* 密码留空表示"只改 SSID、密码不动"，沿用本次开机实际在用的那一份 */
    if (!has_pwd || pwd_buf[0] == 0)
    {
        strncpy((char *)pwd_buf, s_cur_pwd, sizeof(pwd_buf) - 1);
        pwd_buf[sizeof(pwd_buf) - 1] = 0;
    }

    /* 同一时间只允许一组配置在验证：两套参数同时写 Vendor 会互相覆盖 */
    if (s_pend_ready)
    {
        http_send_page(fd, "409 Conflict",
                       "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
                       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                       "<meta http-equiv=\"refresh\" content=\"6;url=/\">"
                       "</head><body style=\"font:15px/1.6 sans-serif;padding:32px\">"
                       "<h3>上一次配置还在验证中</h3>"
                       "<p>请等它出结果（约 25 秒）后再提交。<a href=\"/\">返回</a></p>"
                       "</body></html>");
        return;
    }

    /* 记下提交过的 SSID，失败横幅要显示它 */
    strncpy(s_last_ssid, ssid, sizeof(s_last_ssid) - 1);
    s_last_ssid[sizeof(s_last_ssid) - 1] = 0;

    /* 登记待验证配置。写 Vendor / 关网 / 轮询 / 落盘全部交给 cfg_apply_thread，
     * 本线程只回一个页面 —— HTTP 线程不再拥有 WiFi 与 socket 的生命周期。 */
    strncpy(s_pend_ssid, ssid, sizeof(s_pend_ssid) - 1);
    s_pend_ssid[sizeof(s_pend_ssid) - 1] = 0;
    strncpy(s_pend_pwd, (char *)pwd_buf, sizeof(s_pend_pwd) - 1);
    s_pend_pwd[sizeof(s_pend_pwd) - 1] = 0;
    strncpy(s_pend_devid, devid_in, sizeof(s_pend_devid) - 1);
    s_pend_devid[sizeof(s_pend_devid) - 1] = 0;
    strncpy(s_pend_secret, secret_in, sizeof(s_pend_secret) - 1);
    s_pend_secret[sizeof(s_pend_secret) - 1] = 0;
    s_pend_devid_changed = devid_changed;

    printf("cfg_httpd: queued ssid=%s pwd_len=%d\n", s_pend_ssid, (int)strlen(s_pend_pwd));

    /* 先把"正在验证"页面发回去，再放行验证线程。这 300ms 是留给 lwIP
     * 把响应真正推上线路的 —— 验证线程一关网，这条连接就断了。 */
    http_send_page(fd, "200 OK", SAVE_TESTING_PAGE);
    LOS_Msleep(300);

    s_pend_ready = 1;
}

/***************************************************************
 * 函数名称: cfg_apply_thread
 * 说    明: 配网执行线程。等 handle_save 登记好配置后，在「MQTT 已停手」
 *           的安全点执行：备份 → 写 Vendor → 关网重连 → 15s 验证 →
 *           成功落盘并重启 / 失败回滚并记结果。
 *
 *           为什么要独立线程：旧实现在 HTTP 线程里直接关网，而 HTTP 线程
 *           自己握着一条 TCP 连接、MQTT 线程可能正阻塞在 MQTTYield 里，
 *           netif 一拆两边 socket 同时失效 → 偶发 HardFault（"配网有时死机"）。
 * 参    数: arg 未用
 * 返 回 值: 无（常驻）
 ***************************************************************/
static void cfg_apply_thread(void *arg)
{
    WifiLinkedInfo info = {0};
    unsigned char ssid_buf[WIFI_CFG_MAX_LEN] = {0};
    unsigned char pwd_buf[WIFI_CFG_MAX_LEN]  = {0};
    unsigned char bak_ssid[WIFI_CFG_MAX_LEN] = {0};
    unsigned char bak_pwd[WIFI_CFG_MAX_LEN]  = {0};
    char ssid[WIFI_CFG_MAX_LEN];
    char pwd[WIFI_CFG_MAX_LEN];
    char devid[IOT_DEVID_MAX];
    char secret[65];
    int  devid_changed;
    int  retry;
    int  waited;

    (void)arg;

    while (1)
    {
        if (!s_pend_ready)
        {
            LOS_Msleep(200);
            continue;
        }

        /* ① 快照：此后 handle_save 再被调用也不会改到本次要用的参数 */
        strncpy(ssid, s_pend_ssid, sizeof(ssid) - 1);
        ssid[sizeof(ssid) - 1] = 0;
        strncpy(pwd, s_pend_pwd, sizeof(pwd) - 1);
        pwd[sizeof(pwd) - 1] = 0;
        strncpy(devid, s_pend_devid, sizeof(devid) - 1);
        devid[sizeof(devid) - 1] = 0;
        strncpy(secret, s_pend_secret, sizeof(secret) - 1);
        secret[sizeof(secret) - 1] = 0;
        devid_changed = s_pend_devid_changed;

        /* ② 通知 MQTT 线程停手，并等它确认已退出 MQTTYield。
         *    这是根治的关键：只要它还在 yield 里，就绝不能动 netif。 */
        g_mqtt_parked = 0;
        g_cfg_testing = 1;

        for (waited = 0; (waited < 80) && !g_mqtt_parked; waited++)
        {
            LOS_Msleep(100);
        }
        if (g_mqtt_parked)
        {
            printf("cfg_apply: mqtt parked after %dms\n", waited * 100);
        }
        else
        {
            /* 理论上等不到（yield 超时 5s < 8s）。真出现说明 MQTT 线程卡住了，
             * 但不无限等：关网本身会打断那次 yield，只是风险更高，留日志备查。 */
            printf("cfg_apply: WARN mqtt not parked in 8s, go ahead\n");
        }

        /* ③ 备份当前能用的账号：验证失败要回退，错误 WiFi 绝不落盘 */
        strncpy((char *)bak_ssid, s_cur_ssid, sizeof(bak_ssid) - 1);
        bak_ssid[sizeof(bak_ssid) - 1] = 0;
        strncpy((char *)bak_pwd, s_cur_pwd, sizeof(bak_pwd) - 1);
        bak_pwd[sizeof(bak_pwd) - 1] = 0;

        /* ④ 写新账号并重连。此刻 MQTT 已停、HTTP 那条连接已关，
         *    全系统只有这条线程在动 WiFi。 */
        strncpy((char *)ssid_buf, ssid, sizeof(ssid_buf) - 1);
        strncpy((char *)pwd_buf, pwd, sizeof(pwd_buf) - 1);
        VendorSet(VENDOR_ID_WIFI_ROUTE_SSID, ssid_buf, sizeof(ssid_buf));
        VendorSet(VENDOR_ID_WIFI_ROUTE_PASSWD, pwd_buf, sizeof(pwd_buf));

        printf("cfg_apply: try ssid=%s pwd_len=%d\n", ssid, (int)strlen(pwd));
        SetWifiModeOff();
        SetWifiModeOn();

        /* ⑤ 轮询拿 IP：最多约 15s（30 × 500ms） */
        info.ipAddress = 0;
        for (retry = 0; retry < 30; retry++)
        {
            memset(&info, 0, sizeof(info));
            if (GetLinkedInfo(&info) == WIFI_SUCCESS &&
                info.connState == WIFI_CONNECTED &&
                info.ipAddress != 0)
            {
                break;
            }
            LOS_Msleep(500);
        }

        if (info.ipAddress != 0)
        {
            /* 验证通过：先落盘再重启。身份与 WiFi 一起写，避免"网通了身份没写"的半套配置 */
            wifi_cfg_save(ssid, pwd);

            if (devid_changed || (secret[0] != 0))
            {
                if (iot_identity_save(devid, secret) != 0)
                {
                    printf("cfg_apply: identity save failed, wifi kept\n");
                }
                else
                {
                    printf("cfg_apply: identity updated -> %s\n", iot_identity_devid());
                }
            }

            g_cfg_last_result = CFG_RESULT_OK;
            printf("cfg_apply: connect ok, reboot to apply\n");
            LOS_Msleep(800);
            RebootDevice(0);

            /* 走到这里说明 RebootDevice 没生效（不该发生）：清标志，避免重复验证 */
            g_cfg_testing = 0;
            s_pend_ready = 0;
        }
        else
        {
            /* 验证失败：回滚账号并连回原网络。
             * 显式 SetWifiModeOn 是为了确定性 —— 不能赌 MQTT 线程一定会重连。 */
            VendorSet(VENDOR_ID_WIFI_ROUTE_SSID, bak_ssid, sizeof(bak_ssid));
            VendorSet(VENDOR_ID_WIFI_ROUTE_PASSWD, bak_pwd, sizeof(bak_pwd));
            SetWifiModeOn();
            g_cfg_last_result = CFG_RESULT_FAIL;
            printf("cfg_apply: connect failed, reverted to %s\n", (char *)bak_ssid);

            g_cfg_testing = 0;
            s_pend_ready = 0;
        }
    }
}

/* ------------------------------------------------------------------
 * 请求处理
 * ------------------------------------------------------------------ */

/***************************************************************
 * 函数名称: handle_client
 * 说    明: 收一个完整请求 → 分发 → 回应
 *           每次只处理一个连接，回完就关（Connection: close），
 *           配置页访问频率极低，没必要做 keep-alive。
 * 参    数: fd 客户端 socket
 * 返 回 值: 无
 ***************************************************************/
static void handle_client(int fd)
{
    int total = 0;
    int n = 0;
    int header_end = -1;
    char *p = NULL;

    /* ① 读到请求头结束（\r\n\r\n） */
    while (total < CFG_HTTP_BUF_LEN - 1)
    {
        n = recv(fd, s_req + total, CFG_HTTP_BUF_LEN - 1 - total, 0);
        if (n <= 0)
        {
            return;             /* 对端关掉或出错，直接放掉这个连接 */
        }
        total += n;
        s_req[total] = 0;

        p = strstr(s_req, "\r\n\r\n");
        if (p != NULL)
        {
            header_end = (int)(p - s_req) + 4;
            break;
        }
    }

    if (header_end < 0)
    {
        http_send_page(fd, "400 Bad Request", "<h3>400 Bad Request</h3>");
        return;
    }

    /* ② GET：不管什么路径都回配置页（顺带应付 /favicon.ico） */
    if (strncmp(s_req, "POST ", 5) != 0)
    {
        send_config_page(fd, s_cur_ssid);
        return;
    }

    /* ③ POST：先按 Content-Length 把表单体收全 */
    {
        int content_len = 0;
        char *cl = strstr(s_req, "Content-Length:");
        if (cl == NULL)
        {
            cl = strstr(s_req, "content-length:");
        }
        if (cl != NULL)
        {
            content_len = atoi(cl + 15);
        }

        if (content_len > 0)
        {
            while ((header_end + content_len) > total && total < CFG_HTTP_BUF_LEN - 1)
            {
                n = recv(fd, s_req + total, CFG_HTTP_BUF_LEN - 1 - total, 0);
                if (n <= 0)
                {
                    break;
                }
                total += n;
                s_req[total] = 0;
            }

            if ((header_end + content_len) <= total)
            {
                s_req[header_end + content_len] = 0;    /* 只认表单体内部，别带到下一个请求 */
            }
            else
            {
                content_len = total - header_end;       /* 没收全就按已收到的处理 */
            }
        }

        if (content_len <= 0)
        {
            http_send_page(fd, "400 Bad Request", "<h3>400 Bad Request</h3>");
            return;
        }

        if (strncmp(s_req + 5, "/save", 5) == 0)
        {
            handle_save(fd, s_req + header_end, content_len);
        }
        else
        {
            send_config_page(fd, s_cur_ssid);
        }
    }
}

/***************************************************************
 * 函数名称: cfg_http_thread
 * 说    明: HTTP 服务线程：bind 80 → accept 循环
 * 参    数: arg 未用
 * 返 回 值: 无
 ***************************************************************/
static void cfg_http_thread(void *arg)
{
    int server_fd = -1;
    int ret = 0;
    int flag = 1;
    struct sockaddr_in serv_addr = {0};
    struct sockaddr_in cli_addr = {0};

    (void)arg;

    server_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server_fd < 0)
    {
        printf("cfg_httpd: create socket failed\n");
        return;
    }

    setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &flag, sizeof(int));

    serv_addr.sin_family = AF_INET;
    serv_addr.sin_addr.s_addr = htonl(INADDR_ANY);
    serv_addr.sin_port = htons(CFG_HTTP_PORT);

    ret = bind(server_fd, (struct sockaddr *)&serv_addr, sizeof(serv_addr));
    if (ret < 0)
    {
        printf("cfg_httpd: bind %d failed, ret=%d\n", CFG_HTTP_PORT, ret);
        lwip_close(server_fd);
        return;
    }

    ret = listen(server_fd, CFG_HTTP_BACKLOG);
    if (ret != 0)
    {
        printf("cfg_httpd: listen failed, ret=%d\n", ret);
        lwip_close(server_fd);
        return;
    }

    printf("cfg_httpd: listening on port %d, current ssid=%s\n", CFG_HTTP_PORT, s_cur_ssid);

    while (1)
    {
        socklen_t cli_len = sizeof(cli_addr);
        int client_fd = accept(server_fd, (struct sockaddr *)&cli_addr, &cli_len);

        if (client_fd < 0)
        {
            /* 别在出错时空转，让出 CPU 给主线程刷屏 */
            LOS_Msleep(200);
            continue;
        }

        handle_client(client_fd);
        lwip_close(client_fd);

        /* 保存新配置后必须重启才生效（WiFi 连接参数在 SetWifiModeOn 里一次性下发，
         * 运行中改 Vendor 里的值不会立刻重连），所以这里等响应发完再重启。 */
        if (wifi_cfg_need_reboot())
        {
            printf("cfg_httpd: reboot to apply new wifi config\n");
            LOS_Msleep(1200);
            RebootDevice(0);
        }
    }
}

/***************************************************************
 * 函数名称: cfg_httpd_start
 * 说    明: 创建 HTTP 服务线程
 * 参    数: ssid：当前生效的 WiFi 名称
 * 返 回 值: 0 成功，-1 创建线程失败
 ***************************************************************/
int cfg_httpd_start(const char *ssid, const char *current_pwd)
{
    TSK_INIT_PARAM_S task = {0};
    unsigned int thread_id = 0;
    unsigned int ret = LOS_OK;

    if (ssid != NULL)
    {
        strncpy(s_cur_ssid, ssid, sizeof(s_cur_ssid) - 1);
        s_cur_ssid[sizeof(s_cur_ssid) - 1] = 0;
    }

    if (current_pwd != NULL)
    {
        strncpy(s_cur_pwd, current_pwd, sizeof(s_cur_pwd) - 1);
        s_cur_pwd[sizeof(s_cur_pwd) - 1] = 0;
    }

    task.pfnTaskEntry = (TSK_ENTRY_FUNC)cfg_http_thread;
    task.uwStackSize = CFG_HTTP_STACK;
    task.pcName = "cfg_httpd";
    task.usTaskPrio = 25;

    ret = LOS_TaskCreate(&thread_id, &task);
    if (ret != LOS_OK)
    {
        printf("cfg_httpd: create task failed, ret=0x%x\n", ret);
        return -1;
    }

    /* 配网执行线程：与 HTTP 线程分开，专门做「关网 → 重连 → 验证」。
     * 它建不起来不影响浏览配置页，只是保存会停在"验证中"，所以只警告不返回错误。 */
    memset(&task, 0, sizeof(task));
    task.pfnTaskEntry = (TSK_ENTRY_FUNC)cfg_apply_thread;
    task.uwStackSize  = CFG_APPLY_STACK;
    task.pcName       = "cfg_apply";
    task.usTaskPrio   = CFG_APPLY_PRIO;

    ret = LOS_TaskCreate(&thread_id, &task);
    if (ret != LOS_OK)
    {
        printf("cfg_httpd: create apply task failed, ret=0x%x\n", ret);
    }

    return 0;
}
