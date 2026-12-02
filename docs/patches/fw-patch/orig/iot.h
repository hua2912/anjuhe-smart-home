#ifndef _IOT_H_
#define _IOT_H_

#include <stdbool.h>
#include <stdint.h>   /* uint8_t / uint16_t：告警事件上报的形参用 */

typedef struct
{
    double illumination;
    double temperature;
    double humidity;
    /* 新增：可燃气浓度 与 人体活动 */
    double gas_ppm;   /* MQ-2 可燃气浓度 ppm，< 0 表示未校准 */
    bool   presence;  /* 人体红外：true 有人 */
    /* 加速度（MPU6050 ±16g，单位 g）。accel_mag < 0 表示本拍读取失败，整组不上报 */
    double accel_x;
    double accel_y;
    double accel_z;
    double accel_mag; /* 三轴合模值，静止≈1.0，剧烈碰撞可冲到 2 以上 */
    /* FR-2.5 跌倒告警：true 表示当前处于跌倒告警窗口内（上报 fallStatus=ON） */
    bool fall_active;
    /* K3 手动求助按钮状态：true 表示 K3 已被按下、正在求助（上报 k3Status=ON）。
     * K3 是 toggle 语义（按一下开、再按一下关），所以这里反映的是【当前是否开着】，
     * 不是"这一拍有没有被按"的瞬时脉冲。 */
    bool k3_state;
    /* 门窗磁（干簧管，GPIO0_PB0）：true = 门开着（上报 doorStatus=ON）。
     * 主循环用 door_poll() 消抖后的稳定值填这里，不是瞬时电平。 */
    bool door_open;
} e_iot_data;

/* 云端下发命令：当前设备不再支持任何命令。
 * 原 light_control（配 lightStatus 属性）已随属性一起下线 —— 屏上那个灯开关早就没了，
 * lightStatus 恒为 OFF，留着只会让云端收到一条没信息量的直线。 */

int wait_message();
void mqtt_init();
unsigned int mqtt_is_connected();
void send_msg_to_mqtt(e_iot_data *iot_data);

/* 上报一条告警事件（断网补报通道，topic 为 sys/events/up）。
 * 返回 0 成功、-1 失败；失败时调用方必须保留该事件以便重试。 */
/*
 * 上报一条告警事件。
 * cause：环境告警的具体原因，取值 "gas" / "temp" / "humi"，其余类型传 NULL 或 ""。
 *        服务端据此直接决定是「可燃气异常」还是「环境异常」，不再靠设备影子猜。
 */
int send_alarm_event_to_mqtt(uint8_t type, uint8_t state, uint16_t seq,
                             const char *event_time, const char *cause);

#endif // _IOT_H_