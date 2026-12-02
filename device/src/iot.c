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
#include <stdlib.h>
#include <string.h>     /* strstr / memcpy：按 topic 分流要用 */

#include "MQTTClient.h"
#include "cJSON.h"
#include "cmsis_os2.h"
#include "config_network.h"
#include "iot.h"
#include "iot_identity.h"   /* 云身份：出厂默认值 + flash 覆盖，支持多家庭分发 */
#include "los_task.h"
#include "ohos_init.h"
#include "smart_home_event.h"
#include "smart_home.h"      /* 运行时阈值：g_*_alarm_* + threshold_apply() */


/* 服务器地址与设备身份无关，固定不变 */
#define HOST_ADDR "your-instance-id.st1.iotda-device.cn-north-4.myhuaweicloud.com"

/* device_id / secret / clientId 不再用宏写死：
 * 统一由 iot_identity 模块提供（flash 优先，没配过用出厂默认）。
 * 这样同一份固件烧给不同家庭，只要在配网页填各自的身份即可。
 * 详见 include/iot_identity.h。 */

#define MAX_BUFFER_LENGTH 512
#define MAX_STRING_LENGTH 64

/* 新增的两个属性：华为云 IoTDA 的 smartHome 服务里必须先建好 gas / presence，
 * 否则平台可能整条属性上报都不受理。不需要时可置 0 只保留屏上显示。 */
#define IOT_REPORT_SAFETY 1

/* 门窗磁（GPIO0_PB0）是否上报 doorStatus。
 *
 * ⚠️ 打开前必须先在 IoTDA 控制台做两件事，顺序不能反：
 *     ① 产品 → 服务 smartHome → 添加属性 `doorStatus`，数据类型 string，
 *        枚举填 ON,OFF（访问方式：可读）；
 *     ② 点【发布】模型。
 *    模型没发布就烧这版固件，平台会拒掉**整条**属性上报（不是只丢这一个字段），
 *    设备端 publish 失败 → mqttConnectFlag 清零 → 无限重连，
 *    现场表现就是"所有数据都没了"，很难往这个小字段上想。
 *    所以还没来得及改控制台时，把这里改成 0，先只报原来的 11 个属性。 */
#define IOT_REPORT_DOOR_STATUS 1

/* 断网补报的告警走哪个 topic
 *   1 = $oc/devices/{id}/sys/messages/up  设备消息上报（当前默认）
 *       平台不校验物模型、原样透传给 AMQP 与规则引擎，"消息跟踪"里也能看到。
 *       **控制台不需要配任何东西。**
 *   0 = $oc/devices/{id}/sys/events/up    设备事件上报
 *       语义最正（自带 event_time），但要求物模型里定义了 event_type=alarm。
 *       华为云新版"在线自定义模型"只有「添加属性」「添加命令」，
 *       没有「添加事件」按钮，事件得靠 Excel 导入或上传模型文件才能加进去。
 *       哪天你在控制台把事件定义好了，把这个改成 0 即可切回。 */
#define ALARM_REPORT_USE_MESSAGES 1

static unsigned char sendBuf[MAX_BUFFER_LENGTH];
static unsigned char readBuf[MAX_BUFFER_LENGTH];

Network network;
MQTTClient client;

/* 身份相关的全部由 iot_identity 模块在 mqtt_init() 里填，这里只留空缓冲区。
 * 长度按 device_id 最长 62 字符算：topic 前缀 12 + id 62 + 后缀 26 约 100，
 * 给到 160 足够；mqtt_devid 96 是给 clientId 拼接留的余量。 */
static char mqtt_devid[96]={0};
static char mqtt_pwd[80]={0};
static char mqtt_username[96]={0};
static char mqtt_hostaddr[64]=HOST_ADDR;

static char publish_topic[160] = {0};
static char subcribe_topic[160] = {0};
static char response_topic[160] = {0};

static unsigned int mqttConnectFlag = 0;

/***************************************************************
* 函数名称: send_msg_to_mqtt
* 说    明: 把一拍传感器读数按物模型组装成 JSON 并发布到属性上报 topic
*
* 这里是全链路最脆弱的一环 —— **字段名契约**：
*   "illumination / temperature / humidity / gas / presence / accelX / accelY /
*    accelZ / accelMag / fallStatus / k3Status / doorStatus" 这 12 个名字必须和
*   华为云控制台的产品模型**逐字一致**（大小写、驼峰都不能差）。
*   改一处不改另一处不会报错，只会表现为「那个字段在云端永远是 null」，
*   排查时极难定位。同理，新增字段必须先在控制台加属性并发布，否则
*   **整条上报会被平台拒收**（不是只丢那个字段）。
*
* 两个哨兵约定：
*   - accel_mag < 0 表示本拍 MPU6050 读取失败 → 4 个加速度属性整组不发，
*     避免把 -1 写进历史曲线（读失败 ≠ 读数是 0）；
*   - gas_ppm < 0 在调用方已归零，这里不再做范围校验。
*
* 失败处理：mqttConnectFlag 为 0 时直接返回，**不重试、不排队**。
* 告警走的是另一条队列（alarm_queue），属性读数丢一拍无所谓。
***************************************************************/
void send_msg_to_mqtt(e_iot_data *iot_data) {
  int rc;
  MQTTMessage message;
  char payload[MAX_BUFFER_LENGTH] = {0};

  if (mqttConnectFlag == 0) {
    printf("mqtt not connect\n");
    return;
  }
  
  cJSON *root = cJSON_CreateObject();
  if (root != NULL) {
    cJSON *serv_arr = cJSON_AddArrayToObject(root, "services");
    cJSON *arr_item = cJSON_CreateObject();
    cJSON_AddStringToObject(arr_item, "service_id", "smartHome");
    cJSON *pro_obj = cJSON_CreateObject();
    cJSON_AddItemToObject(arr_item, "properties", pro_obj);

    // 光照强度
    cJSON_AddNumberToObject(pro_obj, "illumination", iot_data->illumination);
    // 温度
    cJSON_AddNumberToObject(pro_obj, "temperature", iot_data->temperature);
    // 湿度
    cJSON_AddNumberToObject(pro_obj, "humidity", iot_data->humidity);

#if IOT_REPORT_SAFETY
    /* 可燃气浓度（MQ-2，ppm）*/
    cJSON_AddNumberToObject(pro_obj, "gas", iot_data->gas_ppm);
    /* 人体活动：ON 有人 / OFF 无人 */
    if (iot_data->presence == true) {
      cJSON_AddStringToObject(pro_obj, "presence", "ON");
    } else {
      cJSON_AddStringToObject(pro_obj, "presence", "OFF");
    }
    /* 加速度三轴 + 合模值（单位 g）。accel_mag < 0 表示 MPU6050 本拍读取失败，
     * 整组不上报，免得把 -1 这个哨兵值写进云端历史。 */
    if (iot_data->accel_mag >= 0.0) {
      cJSON_AddNumberToObject(pro_obj, "accelX", iot_data->accel_x);
      cJSON_AddNumberToObject(pro_obj, "accelY", iot_data->accel_y);
      cJSON_AddNumberToObject(pro_obj, "accelZ", iot_data->accel_z);
      cJSON_AddNumberToObject(pro_obj, "accelMag", iot_data->accel_mag);
    }
    /* FR-2.5 跌倒告警：ON 表示正处于告警窗口内，OFF 表示已解除。
     * 每次窗口开始/结束各上报一次（主循环检测到状态翻转时会立刻发）。 */
    if (iot_data->fall_active == true) {
      cJSON_AddStringToObject(pro_obj, "fallStatus", "ON");
    } else {
      cJSON_AddStringToObject(pro_obj, "fallStatus", "OFF");
    }
    /* K3 手动求助按钮：ON 正在求助 / OFF 已解除。
     * 语义是【开关当前状态】，不是按键脉冲——K3 本身是 toggle
     * （按一下开、再按一下关），所以 ON 会一直保持到老人再按一次。
     * 与 fallStatus 相互独立：两者可能同时为 ON（先按 K3 又跌倒）。 */
    if (iot_data->k3_state == true) {
      cJSON_AddStringToObject(pro_obj, "k3Status", "ON");
    } else {
      cJSON_AddStringToObject(pro_obj, "k3Status", "OFF");
    }
#endif

#if IOT_REPORT_DOOR_STATUS
    /* 门窗磁（干簧管，PB0）：ON = 门开着，OFF = 门关着。
     *
     * 和 presence 是两码事：PIR 只能说明"屋里有动静"，门磁才是"人出没出门"的硬证据。
     * FR-4「长时间无活动」必须先看门磁——否则老人出门买菜 4 小时，
     * PIR 一直报无人，会被误判成跌倒无人响应。
     *
     * 极性由 drv_door.c 的 DOOR_OPEN_LEVEL 决定，这里只管把布尔翻译成 ON/OFF。
     * 沿用 presence / fallStatus / k3Status 的枚举写法，控制台里 doorStatus
     * 的枚举也要填 ON,OFF，别填 OPEN,CLOSED。 */
    if (iot_data->door_open == true) {
      cJSON_AddStringToObject(pro_obj, "doorStatus", "ON");
    } else {
      cJSON_AddStringToObject(pro_obj, "doorStatus", "OFF");
    }
#endif

    cJSON_AddItemToArray(serv_arr, arr_item);

    char *palyload_str = cJSON_PrintUnformatted(root);
    strcpy(payload, palyload_str);

    cJSON_free(palyload_str);
    cJSON_Delete(root);
  }

  message.qos = 0;
  message.retained = 0;
  message.payload = payload;
  message.payloadlen = strlen(payload);

  sprintf(publish_topic,"$oc/devices/%s/sys/properties/report",mqtt_devid);
  if ((rc = MQTTPublish(&client, publish_topic, &message)) != 0) {
    printf("Return code from MQTT publish is %d\n", rc);
    mqttConnectFlag = 0;
  } else {
    printf("mqtt publish success:%s\n", payload);
  }
}

/***************************************************************
* 函数名称: send_alarm_event_to_mqtt
* 说    明: 上报一条告警事件（断网补报用）
*
*   通道二选一（见 ALARM_REPORT_USE_MESSAGES 宏）：
*
*   ① messages/up（默认）
*        topic = $oc/devices/{device_id}/sys/messages/up
*        设备消息上报。平台不校验物模型、原样透传给 AMQP 与规则引擎，
*        "消息跟踪"里也能看到完整报文。**控制台不需要做任何配置。**
*
*   ② events/up
*        topic = $oc/devices/{device_id}/sys/events/up
*        设备事件上报，语义最正，但要求物模型里已定义 event_type=alarm。
*        华为云新版"在线自定义模型"界面只有「添加属性」「添加命令」，
*        **没有「添加事件」按钮**，事件只能靠 Excel 导入或上传模型文件扎进去。
*
*   两者都不走属性上报的原因：属性上报平台按"接收时间"记录，
*   补 N 条会让历史曲线全堆在补报那一刻，时间彻底失真。
*
* 参    数: type       EVT_TYPE_FALL / EVT_TYPE_K3 / EVT_TYPE_ENV
*           state      1 = 告警开始，0 = 解除
*           seq        全局递增序号，服务端按 deviceId + seq 去重
*           event_time "yyyyMMddTHHmmssZ"（UTC）；传 NULL 或空串则不带该字段，
*                      让平台用接收时间兜底（没校上时只能这样）
* 返 回 值: 0 成功，-1 失败（调用方不要把这条从队列里删掉，下次重试）
***************************************************************/
int send_alarm_event_to_mqtt(uint8_t type, uint8_t state, uint32_t seq,
                             const char *event_time, const char *cause) {
  int rc;
  MQTTMessage message;
  char payload[MAX_BUFFER_LENGTH] = {0};
  char evt_topic[128] = {0};
  char msg_id[16] = {0};
  char *printed = NULL;
  const char *type_str = "unknown";

  if (mqttConnectFlag == 0) {
    return -1;
  }

  switch (type) {
    case 1: type_str = "fall"; break;   /* EVT_TYPE_FALL */
    case 2: type_str = "sos";  break;   /* EVT_TYPE_K3 */
    case 3: type_str = "env";  break;   /* EVT_TYPE_ENV */
    default: break;
  }

  /* 消息 ID：服务端拿它跟 seq 一起做幂等去重。
   * 只用数字，不带 f/ 之类的类型前缀，保证 16 字节缓冲够用。 */
  sprintf(msg_id, "%u", (unsigned)seq);

  cJSON *root = cJSON_CreateObject();
  if (root == NULL) {
    return -1;
  }

#if ALARM_REPORT_USE_MESSAGES
  /* 设备消息上报格式：{ "name": ..., "id": ..., "content": {...} }
   * "id" 用 seq 填，服务端可拿它做幂等去重。 */
  cJSON_AddStringToObject(root, "name", "alarm");
  cJSON_AddStringToObject(root, "id", msg_id);

  cJSON *paras_obj = cJSON_CreateObject();
  cJSON_AddStringToObject(paras_obj, "serviceId", "smartHome");
  cJSON_AddStringToObject(paras_obj, "alarmType", type_str);
  cJSON_AddStringToObject(paras_obj, "alarmState", (state != 0) ? "ON" : "OFF");
  cJSON_AddNumberToObject(paras_obj, "seq", seq);
  /* 环境告警带上是哪一项超了（gas / temp / humi）。
   * 固件内部三个布尔值算得很清楚，不传出去云端就只能靠影子猜 ——
   * 而影子是 10 秒前的采样，峰值经常已经回落，猜错就显示成「环境异常」。
   * 其它类型（跌倒/求助）不传，保持报文短。 */
  if ((cause != NULL) && (cause[0] != 0)) {
    cJSON_AddStringToObject(paras_obj, "cause", cause);
  }
  if ((event_time != NULL) && (event_time[0] != 0)) {
    cJSON_AddStringToObject(paras_obj, "eventTime", event_time);
  }
  cJSON_AddItemToObject(root, "content", paras_obj);
#else
  cJSON *serv_arr = cJSON_AddArrayToObject(root, "services");
  cJSON *arr_item = cJSON_CreateObject();
  cJSON_AddStringToObject(arr_item, "service_id", "smartHome");
  cJSON_AddStringToObject(arr_item, "event_type", "alarm");
  if ((event_time != NULL) && (event_time[0] != 0)) {
    cJSON_AddStringToObject(arr_item, "event_time", event_time);
  }

  cJSON *paras_obj = cJSON_CreateObject();
  cJSON_AddStringToObject(paras_obj, "alarmType", type_str);
  cJSON_AddStringToObject(paras_obj, "alarmState", (state != 0) ? "ON" : "OFF");
  cJSON_AddNumberToObject(paras_obj, "seq", seq);
  if ((cause != NULL) && (cause[0] != 0)) {
    cJSON_AddStringToObject(paras_obj, "cause", cause);
  }
  cJSON_AddItemToObject(arr_item, "paras", paras_obj);

  cJSON_AddItemToArray(serv_arr, arr_item);
#endif

  printed = cJSON_PrintUnformatted(root);
  if (printed == NULL) {
    cJSON_Delete(root);
    return -1;
  }

  /* 长度检查：MAX_BUFFER_LENGTH = 512，事件报文约 200 字节，正常不会溢出，
   * 但这里必须防一手 —— 一旦超了 strcpy 会踩坏栈上的相邻变量。 */
  if (strlen(printed) >= sizeof(payload)) {
    printf("event payload too long: %d\n", (int)strlen(printed));
    cJSON_free(printed);
    cJSON_Delete(root);
    return -1;
  }
  strcpy(payload, printed);
  cJSON_free(printed);
  cJSON_Delete(root);

  /* QoS 0 不是偷懒：QoS1 会等 PUBACK，而 MQTTClientInit 的 command_timeout
   * 是 2000ms，弱网下能把主循环卡住两秒（刷屏和按键都会一起僵住）。
   * 可靠性靠队列兜：publish 返回非 0 就不出队，下一拍重试。 */
  message.qos = 0;
  message.retained = 0;
  message.payload = payload;
  message.payloadlen = strlen(payload);

#if ALARM_REPORT_USE_MESSAGES
  sprintf(evt_topic, "$oc/devices/%s/sys/messages/up", mqtt_devid);
#else
  sprintf(evt_topic, "$oc/devices/%s/sys/events/up", mqtt_devid);
#endif
  rc = MQTTPublish(&client, evt_topic, &message);
  if (rc != 0) {
    printf("event publish fail: %d\n", rc);
    mqttConnectFlag = 0;
    return -1;
  }

  printf("event publish ok:%s\n", payload);
  return 0;
}

/***************************************************************
* 函数名称: threshold_report_to_cloud
* 说    明: 上报当前**实际生效**的阈值
*
*   时机：MQTT 连上后一次、每次云端修改成功后一次。
*   为什么必须由设备上报：服务端保存的是「家属期望值」，
*   设备可能离线没收到、刚重启回了默认值 —— 只有设备自己说
*   "我现在按多少判"，App 才能显示真实状态而不是自欺欺人。
*
*   通道仍是 sys/messages/up，靠 content.thresholdReport=true 区分，
*   不改物模型（加属性要动控制台模型，影子/规则全得跟着改）。
* 返 回 值: 0 成功，-1 失败
***************************************************************/
int threshold_report_to_cloud(void) {
  MQTTMessage message;
  char payload[MAX_BUFFER_LENGTH] = {0};
  char topic[128] = {0};
  char *printed = NULL;
  cJSON *root = NULL;
  cJSON *content = NULL;

  if (mqttConnectFlag == 0) {
    return -1;
  }
  root = cJSON_CreateObject();
  if (root == NULL) {
    return -1;
  }
  cJSON_AddStringToObject(root, "name", "threshold_report");
  content = cJSON_CreateObject();
  cJSON_AddStringToObject(content, "serviceId", "smartHome");
  cJSON_AddBoolToObject(content, "thresholdReport", 1);
  cJSON_AddNumberToObject(content, "tempHigh", g_temp_alarm_c);
  cJSON_AddNumberToObject(content, "humiHigh", g_humi_alarm_pct);
  cJSON_AddNumberToObject(content, "gasHigh", g_gas_alarm_ppm);
  cJSON_AddItemToObject(root, "content", content);

  printed = cJSON_PrintUnformatted(root);
  if (printed == NULL) {
    cJSON_Delete(root);
    return -1;
  }
  if (strlen(printed) >= sizeof(payload)) {
    cJSON_free(printed);
    cJSON_Delete(root);
    return -1;
  }
  strcpy(payload, printed);
  cJSON_free(printed);
  cJSON_Delete(root);

  message.qos = 0;
  message.retained = 0;
  message.payload = payload;
  message.payloadlen = strlen(payload);
  sprintf(topic, "$oc/devices/%s/sys/messages/up", mqtt_devid);
  if (MQTTPublish(&client, topic, &message) != 0) {
    mqttConnectFlag = 0;
    return -1;
  }
  /* 不打浮点：主线程栈 8192，printf 浮点会拉进一大段库代码 */
  printf("threshold report ok: t=%d h=%d g=%d\n",
         (int)g_temp_alarm_c, (int)g_humi_alarm_pct, (int)g_gas_alarm_ppm);
  return 0;
}

/* 从 JSON 里取数字，兼容 35 / "35" 两种写法（云端可能把 decimal 序列化成字符串） */
static int threshold_json_num(cJSON *obj, const char *key, double *out) {
  cJSON *v = cJSON_GetObjectItem(obj, key);
  if (v == NULL) {
    return 0;
  }
  if (cJSON_IsNumber(v)) {
    *out = v->valuedouble;
    return 1;
  }
  if (cJSON_IsString(v)) {
    *out = atof(cJSON_GetStringValue(v));
    return 1;
  }
  return 0;
}

/***************************************************************
* 函数名称: handle_threshold_message
* 说    明: 处理 messages/down 的下发消息（当前只有 set_threshold）
*
*   IoTDA「消息下发」到设备的长这样：
*     {"message_id":"..","name":"set_threshold","message":"{\"tempHigh\":\"40.0\",...}"}
*   message 字段是字符串，需要二次解析；也兼容直接被拍平的情况。
***************************************************************/
static void handle_threshold_message(MessageData *data) {
  char text[MAX_BUFFER_LENGTH] = {0};
  int n = (int)data->message->payloadlen;
  cJSON *root = NULL;
  cJSON *msg = NULL;
  cJSON *inner = NULL;
  double t = 0;
  double h = 0;
  double g = 0;
  int ok = 0;

  if (n <= 0 || n >= (int)sizeof(text)) {
    printf("threshold msg bad len=%d\n", n);
    return;
  }
  memcpy(text, data->message->payload, n);
  root = cJSON_Parse(text);
  if (root == NULL) {
    printf("threshold msg not json\n");
    return;
  }
  msg = cJSON_GetObjectItem(root, "message");
  if ((msg != NULL) && cJSON_IsString(msg)) {
    inner = cJSON_Parse(cJSON_GetStringValue(msg));
  } else {
    inner = cJSON_Duplicate(root, 1);
  }
  if (inner != NULL) {
    if (threshold_json_num(inner, "tempHigh", &t)
        && threshold_json_num(inner, "humiHigh", &h)
        && threshold_json_num(inner, "gasHigh", &g)) {
      ok = threshold_apply(t, h, g) ? 1 : 0;
    }
    cJSON_Delete(inner);
  }
  cJSON_Delete(root);

  if (ok) {
    /* 立刻回报生效值：服务端把 status 从 SENT 改成 APPLIED */
    threshold_report_to_cloud();
  } else {
    printf("threshold rejected (out of range or field missing)\n");
  }
}

/***************************************************************
* 函数名称: mqtt_message_arrived
* 说    明: 接收mqtt数据
* 参    数: MessageData *data
* 返 回 值: 无
***************************************************************/
void mqtt_message_arrived(MessageData *data) {
  int rc;
  cJSON *root = NULL;
  cJSON *cmd_name = NULL;
  char *cmd_name_str = NULL;
  char *request_id_idx = NULL;
  char request_id[40] = {0};
  MQTTMessage message;
  char payload[MAX_BUFFER_LENGTH];
  
  char rsptopic[128] = {0};

  printf("Message arrived on topic %.*s: %.*s\n",
         data->topicName->lenstring.len, data->topicName->lenstring.data,
         data->message->payloadlen, data->message->payload);

  /* ⚠️ 先按 topic 分流。下面解析 request_id 时默认 topic 里一定有
   * "request_id="，而 messages/down 没有 —— 直接走原逻辑会 strstr 得到 NULL，
   * +11 就是野指针，板上表现为偶发死机。 */
  {
    char topic_buf[160] = {0};
    int tlen = (int)data->topicName->lenstring.len;
    if (tlen > (int)sizeof(topic_buf) - 1) {
      tlen = (int)sizeof(topic_buf) - 1;
    }
    memcpy(topic_buf, data->topicName->lenstring.data, tlen);
    if (strstr(topic_buf, "sys/messages/down") != NULL) {
      handle_threshold_message(data);
      return;
    }
  }

  // get request id
  request_id_idx = strstr(data->topicName->lenstring.data, "request_id=");
  strncpy(request_id, request_id_idx + 11, 36);
  // printf("request_id = %s\n", request_id);

  // create response topic
  sprintf(response_topic,"$oc/devices/%s/sys/commands/response",mqtt_devid);
  sprintf(rsptopic, "%s/request_id=%s", response_topic, request_id);
  // printf("rsptopic = %s\n", rsptopic);

  // response message
  message.qos = 0;
  message.retained = 0;
  message.payload = payload;
  sprintf(payload, "{ \
    \"result_code\": 0, \
    \"response_name\": \"COMMAND_RESPONSE\", \
    \"paras\": { \
        \"result\": \"success\" \
    } \
    }");
  message.payloadlen = strlen(payload);

  // publish the msg to responese topic
  if ((rc = MQTTPublish(&client, rsptopic, &message)) != 0) {
    printf("Return code from MQTT publish is %d\n", rc);
    mqttConnectFlag = 0;
  }

  /*{"command_name":"cmd","paras":{"cmd_value":"1"},"service_id":"server"}*/
  /* 当前设备不接受任何云端下发命令：原 light_control 已随 lightStatus 属性一起下线
   * （屏上灯开关早就没了，下发下去也走不到任何驱动）。这里只记一行日志便于排障，
   * 将来要加命令，按 command_name 分发即可。 */
  root =
      cJSON_ParseWithLength(data->message->payload, data->message->payloadlen);
  if (root != NULL) {
    cmd_name = cJSON_GetObjectItem(root, "command_name");
    if (cmd_name != NULL) {
      cmd_name_str = cJSON_GetStringValue(cmd_name);
      printf("command ignored: %s\n",
             (cmd_name_str != NULL) ? cmd_name_str : "(null)");
    }
  }

  cJSON_Delete(root);
}

/***************************************************************
* 函数名称: wait_message
* 说    明: 跑一次 MQTT 事件循环，顺带当作"连接是否还活着"的探测
* 参    数: 无
* 返 回 值: 1 表示连接正常，0 表示已断开（调用方应重连）
*
* ⚠️ 本函数会**阻塞最多 5 秒**（MQTTYield 的超时），这 5 秒里一直在读写
*    socket。配网线程如果要 SetWifiModeOff 拆掉 netif，必须等这里退出来，
*    否则 paho 手里那个 socket 的 pcb 已被释放，下一次收包就是野指针 → HardFault。
*    这就是 iot_thread 必须用 g_cfg_testing/g_mqtt_parked 握手、
*    且检查点必须在 yield **之前**的原因。
***************************************************************/
int wait_message() {
  uint8_t rec = MQTTYield(&client, 5000);
  if (rec != 0) {
    mqttConnectFlag = 0;
  }
  if (mqttConnectFlag == 0) {
    return 0;
  }
  return 1;
}

/***************************************************************
* 函数名称: mqtt_init
* 说    明: mqtt初始化
* 参    数: 无
* 返 回 值: 无
***************************************************************/
void mqtt_init() {
  int rc;
  /* clientId 放局部数组：MQTTString 只保存指针，而本函数连上后不再返回，
   * 所以这块栈内存在整个连接期间都有效。 */
  char client_id[96] = {0};

  printf("Starting MQTT...\n");

  /* ---- ① 加载设备云身份（flash 优先，没配过用出厂默认）----
   * ---- ② 用身份重建全部 topic ----
   * topic 原来是编译期宏 `"$oc/devices/" DEVICE_ID "..."` 展开的，换 device_id
   * 之后必须重新拼，否则会一直往旧设备号上报，云端收到的是别人的设备。 */
  iot_identity_init();
  strncpy(mqtt_devid, iot_identity_devid(), sizeof(mqtt_devid) - 1);
  strncpy(mqtt_username, iot_identity_devid(), sizeof(mqtt_username) - 1);
  strncpy(mqtt_pwd, iot_identity_secret(), sizeof(mqtt_pwd) - 1);

  snprintf(publish_topic, sizeof(publish_topic),
           "$oc/devices/%s/sys/properties/report", mqtt_devid);
  snprintf(subcribe_topic, sizeof(subcribe_topic),
           "$oc/devices/%s/sys/commands/#", mqtt_devid);
  snprintf(response_topic, sizeof(response_topic),
           "$oc/devices/%s/sys/commands/response", mqtt_devid);
  iot_identity_client_id(client_id, sizeof(client_id));

  printf("mqtt: devid=%s, secret len=%d, identity=%s\n",
         mqtt_devid, (int)strlen(mqtt_pwd),
         iot_identity_is_customized() ? "customized" : "factory-default");

  /*网络初始化*/
  NetworkInit(&network);

begin:
  /* 连接网络*/
  printf("NetworkConnect  ...\n");
  NetworkConnect(&network, HOST_ADDR, 1883);
  printf("MQTTClientInit  ...\n");
  /*MQTT客户端初始化*/
  MQTTClientInit(&client, &network, 2000, sendBuf, sizeof(sendBuf), readBuf,
                 sizeof(readBuf));

  MQTTString clientId = MQTTString_initializer;
  clientId.cstring = client_id;

  MQTTString userName = MQTTString_initializer;
  userName.cstring = mqtt_username;

  MQTTString password = MQTTString_initializer;
  password.cstring = mqtt_pwd;

  MQTTPacket_connectData data = MQTTPacket_connectData_initializer;
  data.clientID = clientId;
  data.username = userName;
  data.password = password;
  data.willFlag = 0;
  data.MQTTVersion = 4;
  data.keepAliveInterval = 60;
  data.cleansession = 1;

  printf("MQTTConnect  ...\n");
  rc = MQTTConnect(&client, &data);
  if (rc != 0) {
    printf("MQTTConnect: %d\n", rc);
    NetworkDisconnect(&network);
    MQTTDisconnect(&client);
    osDelay(200);
    goto begin;
  }

  printf("MQTTSubscribe  ...\n");
  sprintf(subcribe_topic,"$oc/devices/%s/sys/commands/#",mqtt_devid);
  rc = MQTTSubscribe(&client, subcribe_topic, 0, mqtt_message_arrived);
  if (rc != 0) {
    printf("MQTTSubscribe: %d\n", rc);
    osDelay(200);
    goto begin;
  }

  /* 阈值下发走「消息下发」通道（不改物模型），设备必须订阅 messages/down。
   * 与 commands 共用同一个回调，回调里按 topic 分流。 */
  sprintf(subcribe_topic,"$oc/devices/%s/sys/messages/down",mqtt_devid);
  rc = MQTTSubscribe(&client, subcribe_topic, 0, mqtt_message_arrived);
  if (rc != 0) {
    printf("MQTTSubscribe messages/down: %d\n", rc);
    osDelay(200);
    goto begin;
  }

  mqttConnectFlag = 1;

  /* 连上就报一次当前生效阈值：服务端/App 才知道板上实际按多少判
   *（重启后回到编译期默认值，这一报能把"App 以为的 40℃"纠正回来）。 */
  threshold_report_to_cloud();
}

/***************************************************************
* 函数名称: mqtt_is_connected
* 说    明: mqtt连接状态
* 参    数: 无
* 返 回 值: unsigned int 状态
***************************************************************/
unsigned int mqtt_is_connected() { return mqttConnectFlag; }
