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

#include "su_03t.h"

#include "los_task.h"
#include "ohos_init.h"

#include "iot_errno.h"
#include "iot_uart.h"

#include "smart_home.h"
#include "smart_home_event.h"

#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

#define UART2_HANDLE EUART2_M1

/* UART 是否已初始化完成。播报可能在启动早期被调用（例如上电就判出告警），
 * 这时写串口是空动作，先挡一下并留一行日志，免得事后查不出声音为什么没出。 */
static volatile bool g_uart_ready = false;

#define MSG_QUEUE_LENGTH                                16
#define BUFFER_LEN                                      50

// extern bool motor_state;
// extern bool light_state;
// extern bool auto_state;
// extern unsigned int m_su03_msg_queue;

/***************************************************************
* 函数名称: su_03t_thread
* 说    明: 语音模块处理线程
* 参    数: 无
* 返 回 值: 无
***************************************************************/
static void su_03t_thread(void *arg)
{
    IotUartAttribute attr;
    // double *data_ptr = NULL;
    unsigned int ret = 0;

    /* 不再先 IoTUartDeinit：此时 UART2 还没初始化过，deinit 只会刷一行
     * [UART:E]LzUartDeinit: id 2, controller has NOT been initialized 的噪音，
     * 而 IoTUartInit 内部本来就会做必要复位（z3 的语音驱动同样去掉了这步）。 */
    
    attr.baudRate = 115200;
    attr.dataBits = IOT_UART_DATA_BIT_8;
    attr.pad = IOT_FLOW_CTRL_NONE;
    attr.parity = IOT_UART_PARITY_NONE;
    /* 收要非阻塞：BLOCK 模式下这个线程会一直挂在 IoTUartRead 里等数据，
     * 等于长期占着 UART 句柄，主线程再调 IoTUartWrite 播报就可能发不出去。
     * z3 的语音驱动用的就是 NONE_BLOCK，这里对齐。 */
    attr.rxBlock = IOT_UART_BLOCK_STATE_NONE_BLOCK;
    attr.stopBits = IOT_UART_STOP_BIT_1;
    attr.txBlock = IOT_UART_BLOCK_STATE_BLOCK;
    
    ret = IoTUartInit(UART2_HANDLE, &attr);
    if (ret != IOT_SUCCESS)
    {
        printf("%s, %d: IoTUartInit(%d) failed!\n", __FILE__, __LINE__, ret);
        return;
    }

    g_uart_ready = true;

    event_info_t event = {0};
    event.event = event_su03t;

    while(1)
    {
        uint8_t data[64] = {0};
        /* IoTUartRead 返回 int，出错时是负数。原先用 uint8_t 接会把 -1 截成 255，
         * 于是 rec_len != 0 成立，缓冲区里的垃圾被当成命令码解析 ——
         * z3 那边的语音驱动就在注释里专门标过这个坑。这里一并改掉。 */
        int rec_len = IoTUartRead(UART2_HANDLE, data, sizeof(data));

        if (rec_len >= 2)
        {
            uint16_t command = (uint16_t)((data[0] << 8) | data[1]);
            event.data.su03t_data = command;
            smart_home_event_send(&event);
            #if 0
            if (command == auto_state_on)
            {
                auto_state = true;
            }
            else if (command == auto_state_off)
            {
                auto_state = false;
            }
            else if(command == light_state_on)
            {
                light_state = true;
            }
            else if(command == light_state_off)
            {
                light_state = false;
            }
            else if(command == motor_state_on)
            {
                motor_state = true;
            }
            else if(command == motor_state_off)
            {
                motor_state = false;
            }
            else if(command == temperature_get)
            {
                su03t_send_double_msg(1, data_ptr[1]);
            }
            else if(command == humidity_get)
            {
                su03t_send_double_msg(2, data_ptr[2]);
            }
            else if(command == illumination_get)
            {
                su03t_send_double_msg(3, data_ptr[0]);
            }
            #endif
        }

        /* 非阻塞读，100ms 轮询：原来 500ms 会让"说完话到系统响应"多出最多半秒延迟 */
        LOS_Msleep(100);
    }
}

/***************************************************************
* 函数名称: su03t_send_double_msg
* 说    明: 发送double类型数据到语音模块
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void su03t_send_double_msg(uint8_t index, double dat)
{
    uint8_t buf[50] = {0};
    uint8_t *buf_ptr = buf;
    uint8_t *u8_ptr = (uint8_t *)&dat;

    *buf_ptr = 0xAA;
    buf_ptr++;
    *buf_ptr = 0x55;
    buf_ptr++;
    *buf_ptr = index;
    buf_ptr++;

    for (uint8_t i = 0; i < sizeof(double); i++)
    {
        *buf_ptr = u8_ptr[i];
        buf_ptr++;
    }

    *buf_ptr = 0x55;
    buf_ptr++;
    *buf_ptr = 0xAA;

    IoTUartWrite(UART2_HANDLE, buf, sizeof(buf));
}

/***************************************************************
* 函数名称: su03t_play
* 说    明: 让语音模块播报指定编号的词条
* 参    数: idx 词条编号（见 su_03t.h 的 voice_index 枚举）
* 返 回 值: 无
***************************************************************/
void su03t_play(unsigned char idx)
{
    /* SU-03T 播报帧：AA 55 <消息号> <参数> 55 AA。
     * 帧长必须和平台「串口输入」里配的参数类型一致，否则模块不认：
     *   无参数 5 字节 / int 9 字节 / double 13 字节。
     * （之前照 z3 文档写成 6 字节 AA 55 idx 00 55 AA，参数只有 1 字节，
     *   不是任何合法长度，所以帧发出去了模块也没反应。） */
#if (SU03T_PLAY_ARG == SU03T_ARG_DOUBLE)
    uint8_t frame[13] = {0xAA, 0x55, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x55, 0xAA};
#elif (SU03T_PLAY_ARG == SU03T_ARG_INT)
    uint8_t frame[9]  = {0xAA, 0x55, 0, 0, 0, 0, 0, 0x55, 0xAA};
#else
    uint8_t frame[5]  = {0xAA, 0x55, 0, 0x55, 0xAA};
#endif

    if (g_uart_ready == false)
    {
        printf("su03t: play(%d) skipped, uart not ready\n", (int)idx);
        return;
    }

    frame[2] = (uint8_t)idx;

    /* 打一行日志：排障时先看这句在不在。
     *   没有这行  → 跌倒事件没走到这儿（判定没出 / 被别处拦掉）
     *   有这行但没声 → 帧发出去了，问题在模块侧（帧长与平台配置不匹配 / 接线 / 词条） */
    printf("su03t: play idx=%d, len=%d, head %02X %02X %02X ... %02X %02X\n",
           (int)idx, (int)sizeof(frame), frame[0], frame[1], frame[2],
           frame[sizeof(frame) - 2], frame[sizeof(frame) - 1]);

    IoTUartWrite(UART2_HANDLE, frame, sizeof(frame));
}

/***************************************************************
* 函数名称: su03t_init
* 说    明: 语音模块初始化
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void su03t_init(void)
{
    unsigned int thread_id;
    TSK_INIT_PARAM_S task = {0};
    unsigned int ret = LOS_OK;

    task.pfnTaskEntry = (TSK_ENTRY_FUNC)su_03t_thread;
    task.uwStackSize = 2048;
    task.pcName = "su-03t thread";
    task.usTaskPrio = 24;
    ret = LOS_TaskCreate(&thread_id, &task);
    if (ret != LOS_OK)
    {
        printf("Falied to create task ret:0x%x\n", ret);
        return;
    }
}
