# 安居鹤 · 北向服务端配置模板

技术栈：Spring Boot 3.x + JDK 21 + MyBatis-Plus + MySQL 8 + qpid-jms-client（AMQP 1.0）+ huaweicloud-sdk-java-iotda。

## 文件说明

| 文件 | 用途 | 能否提交 |
| --- | --- | --- |
| `application.yml` | 主配置，只放占位与环境变量引用 | 可以 |
| `application-local.example.yml` | 本机配置模板，复制为 `application-local.yml` 后填写 | 模板可以，填写后的文件禁止提交 |

用法：把 `application.yml` 与填写后的 `application-local.yml` 放进 Spring Boot 项目的
`src/main/resources/`，启动时加 `--spring.profiles.active=local` 自动叠加覆盖（同名 key 以 local 为准）。

## 一、凭证从哪取

| 配置项 | 取法 |
| --- | --- |
| `ak` / `sk` | 华为云控制台「我的凭证 → 访问密钥」，创建后立即保存 |
| `project-id` | 控制台「我的凭证 → 项目列表」中 `cn-north-4` 对应的一行 |
| `amqp.access-key` / `access-code` | IoTDA 控制台「总览 → 接入信息 → AMQP 服务端订阅」，「接入凭证管理」生成 |
| `amqp.host` / `queue-name` | 同上，接入信息中的连接地址与「服务端订阅 → AMQP → 队列」 |
| `default-device-id` | 设备接入控制台 → 设备列表，填你注册的设备 ID；与固件 `iot_identity.h` 保持一致 |
| MySQL 账号 | 自行创建；建议应用账号只授权 `anjuhe.*` 的增删改查，不使用 root |

## 二、三组凭证别搞混

| 名称 | 形态 | 用途 |
| --- | --- | --- |
| 账号 AK/SK | AK 20 位 / SK 40 位 | 调应用侧管理 API（查设备、下发命令、拉影子） |
| IoTDA 接入凭证 | access_key 8 位 / access_code 32 位 | 连 AMQP 队列收设备上报，不是账号 AK/SK |
| 设备密钥 | 平台随机生成或自定义（8~64 位） | 设备自己连 MQTT 用，服务端不参与 |

填错这一层通常表现为「API 能调通，但 AMQP 一直连不上」。

## 三、初始化数据库

```bash
mysql -uroot -p < db/anjuhe_schema.sql          # 会 DROP DATABASE anjuhe，仅空库或重建时用
mysql -uroot -p < db/partition_maintenance.sql  # 建分区维护存储过程
mysql -uroot -p -e "CALL anjuhe.sp_maintain_sensor_sample(3)"
```

## 四、验证 AK/SK 是否配对

安装华为云 KooCLI 后执行：

```bash
hcloud IoTDA ListDevices --cli-region=cn-north-4 ^
  --cli-access-key=<AK> ^
  --cli-secret-key=<SK> ^
  --cli-project-id=<PROJECT_ID> ^
  --limit=1
```

返回设备列表说明三样全对。报 `APIGW.0301` / 签名错误 → AK 或 SK 不对；报 `401` 但签名没错 → project_id 不对。

## 五、配置一致性

1. **阈值必须与固件一致**：服务端 `anjuhe.alert.*` 应等于固件
   `include/smart_home.h` 的 `TEMP_ALARM_C` / `HUMI_ALARM_PCT` 和 `include/drv_mq2.h` 的 `GAS_ALARM_PPM`，
   否则会出现「设备报了异常、服务端不认」。
2. **跌倒确认时长**：服务端 `fall-confirm-seconds` 只用于解释设备先语音询问的时间，
   真正计时在固件 `FALL_ASK_MS`，改固件要同步改这里。

## 六、AMQP 连不上时的排查顺序

1. `access-key` 是否误填成账号 AK（8 位 vs 20 位）
2. 队列是否存在、`queue-name` 是否一字不差
3. `host` 不要带 `amqps://` 前缀，只填域名，`use-ssl: true` 负责加密
4. 端口：SSL 用 `5671`，非 SSL 用 `5672`
5. 打开 `logging.level.com.anjuhe.ingress.IotDaAmqpListener: DEBUG` 观察握手过程
