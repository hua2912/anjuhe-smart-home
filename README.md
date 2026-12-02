# 安居鹤 · 智慧家居

> **状态：已完成（WIP）**。四端已打通并完成端到端自测，但仍在迭代，接口与数据库结构可能调整。
> 本项目包含南向设备固件、北向 HarmonyOS App、Spring Boot 服务端与 MySQL 数据库的完整实现。

「安居鹤」面向独居老人居家照护场景：开发板采集温湿度、光照、可燃气体、人体、门磁、跌倒等数据，
经华为云 IoTDA 接入自建服务端，家属与社区网格员通过 HarmonyOS App 查看状态、接收告警并闭环处置，
语音模块负责现场播报与语音控制。

## 系统架构

```mermaid
flowchart LR
    subgraph 家庭现场
        B["RK2206 通晓开发板<br/>SHT30 / BH1750 / MQ2 / PIR / 门磁<br/>MPU6050 / 电机 / RGB / LCD / SU-03T"]
    end
    B -- "MQTT over TLS" --> C["华为云 IoTDA<br/>设备接入 + 物模型"]
    C -- "AMQP 1.0 服务端订阅" --> S["Spring Boot 服务端<br/>JDK 21 + MyBatis-Plus"]
    S <-- "HTTP / WebSocket" --> A["HarmonyOS App<br/>ArkTS"]
    S --> D[("MySQL 8<br/>设备影子 / 采样 / 告警 / 简报")]
    S -. "应用侧 API（可选）" .-> C
```

- **南向**：`device/`，OpenHarmony LiteOS-M，GN 构建，基于 iSoftStone 通晓开发板 SDK。
- **北向**：`app/`，HarmonyOS ArkTS 工程（DevEco Studio，compatibleSdkVersion 6.1.1(24)）。
- **服务端**：`server/`，Spring Boot 3 + JDK 21 + MyBatis-Plus，订阅 IoTDA 的 AMQP 队列并对外提供 REST/WS。
- **数据库**：`db/`，MySQL 8 建表与种子数据脚本。

## 目录结构

```
.
├── device/                 # 南向固件（RK2206 / LiteOS-M）
│   ├── BUILD.gn            # 静态库 iot_smart_home_example
│   ├── iot_smart_home_example.c
│   ├── include/            # 驱动与业务头文件（含 iot_identity.h 设备身份）
│   ├── src/                # 驱动、传感器、告警队列、IoT、配网、语音…
│   ├── docs/figures/       # 原理图与华为云配置截图
│   └── README_zh.md        # 原 SDK 示例说明（含更多硬件细节）
├── app/                    # 北向 HarmonyOS App（DevEco Studio 工程）
│   ├── entry/src/main/ets/ # 页面与服务层（CloudConfig.ets 是唯一对接配置）
│   └── build-profile.json5
├── server/                 # Spring Boot 服务端
│   ├── src/main/java/com/anjuhe/server/
│   ├── src/main/resources/application.yml
│   ├── http/api.http       # 接口调试样例
│   └── pom.xml
├── db/                     # MySQL 脚本
│   ├── anjuhe_schema.sql   # 建库建表 + 演示种子
│   ├── partition_maintenance.sql
│   └── *.sql               # 传感器/阈值/多角色等增量表
├── docs/
│   ├── Z3-华为云与语音模块配置指南.md
│   ├── 北向服务端配置/      # 配置模板与凭证获取说明
│   ├── e2e-selftest-report.md
│   ├── shots/              # App 界面截图
│   ├── ui/                 # 可独立预览的 Web 演示稿
│   ├── yuyin/jx_firm/      # SU-03T 语音固件与配置
│   ├── patches/fw-patch/   # 本次扩展的固件改动（new/orig 对照）
│   └── tools/ext_pir_sim.py
└── LICENSE                 # Apache-2.0
```

## 快速开始

### 0. 准备

| 项 | 要求 |
| --- | --- |
| 开发板 | 通晓 RK2206 开发板（iSoftStone 教育版）及配套底板 |
| 外设 | SHT30、BH1750、MQ2、PIR、门磁、MPU6050、电机、RGB 灯、LCD、SU-03T 语音模块 |
| SDK | [txsmartropenharmony](https://gitee.com/isoh_edu/txsmartropenharmony)（OpenHarmony LiteOS-M for RK2206） |
| 云平台 | 华为云账号，开通 IoTDA（标准版/基础版均可） |
| 服务端 | JDK 21、Maven 3.9+、MySQL 8 |
| App | DevEco Studio（API 24 / 6.1.1）、HarmonyOS 真机或模拟器 |

三端不在同一台机器时，请保证手机与运行服务端的电脑处于同一局域网。

### 1. 数据库

```bash
mysql -uroot -p < db/anjuhe_schema.sql           # 建库 anjuhe、建表并写入演示数据
mysql -uroot -p < db/partition_maintenance.sql   # 采样表分区维护存储过程
mysql -uroot -p -e "CALL anjuhe.sp_maintain_sensor_sample(3)"
```

`anjuhe_schema.sql` 开头会 `DROP DATABASE anjuhe`，仅用于空库或重建。

演示账号与设备在种子数据中已就绪：手机号 `13800138000`，验证码固定 `123456`（演示模式），
设备 ID `demo_device_01`。

### 2. 服务端

```bash
cd server
cp ../docs/北向服务端配置/application-local.example.yml src/main/resources/application-local.yml
# 编辑 application-local.yml：MySQL 账号、华为云 AK/SK、project-id、AMQP 接入凭证等
mvn -DskipTests package
java -jar target/anjuhe-server-*.jar --spring.profiles.active=local
```

默认监听 `8080`，健康检查：`curl http://127.0.0.1:8080/api/health`。

- 未配置华为云凭证时，设备上报链路会跳过，但 `/api/mock/report` 等本地接口仍可用，适合先跑通服务端。
- 阈值必须与固件保持一致（`anjuhe.alert.*` 对应 `device/include/smart_home.h`），否则会出现
  「设备报异常、服务端不认」。
- 各凭证从哪申请、三组凭证的区别，见 [docs/北向服务端配置/README.md](docs/北向服务端配置/README.md)。

> `src/main/resources/application-local.yml` 已被 `.gitignore` 忽略，**不要提交**。

### 3. 南向设备

1. 获取 SDK 并按官方说明完成依赖下载：

   ```bash
   git clone https://gitee.com/isoh_edu/txsmartropenharmony.git
   cd txsmartropenharmony
   ./build/prebuilts_download.sh
   python3 -m pip install --user build/lite
   ```

2. 把本仓库 `device/` 的内容复制为示例工程：

   ```bash
   mkdir -p vendor/isoftstone/rk2206/samples/e1_iot_smart_home_hwiot
   cp -r /path/to/anjuhe-smart-home/device/. \
         vendor/isoftstone/rk2206/samples/e1_iot_smart_home_hwiot/
   ```

3. 修改 `vendor/isoftstone/rk2206/samples/BUILD.gn`，使本示例参与编译（与其它示例互斥，
   LCD/NFC 等符号会冲突，需注释掉其它示例）：

   ```gn
   "./e1_iot_smart_home_hwiot:iot_smart_home_example",
   ```

4. 修改 `device/rockchip/rk2206/sdk_liteos/Makefile` 的链接项：

   ```makefile
   hardware_LIBS = -lhal_iothardware -lhardware -liot_smart_home_example,
   ```

5. 填写你的 WiFi 与设备身份（仓库内均为占位值）：

   - `iot_smart_home_example.c`：`ROUTE_SSID` / `ROUTE_PASSWORD`
   - `include/iot_identity.h`：`IOT_DEFAULT_DEVICE_ID` / `IOT_DEFAULT_DEVICE_SECRET` / `IOT_CLIENT_ID_TS`
   - `src/iot.c`：`HOST_ADDR`（IoTDA 设备接入域名，格式
     `{instance-id}.st1.iotda-device.cn-north-4.myhuaweicloud.com`）

   也可以在设备配网页（`cfg_httpd`）里填写 WiFi 与设备身份，无需改代码重编。

6. 编译烧录：

   ```bash
   hb set -root .
   hb set          # 选择 rk2206 产品
   hb build -f
   ```

   产物烧录到开发板后，按 RESET，串口可见 `============= smart home example ==============` 日志。

硬件接线、外设原理图与云平台物模型创建步骤见 [device/README_zh.md](device/README_zh.md)。

### 4. 北向 App

1. DevEco Studio 打开 `app/` 目录，等待同步完成（`oh_modules` 会自动生成，不入库）。
2. 修改 [app/entry/src/main/ets/service/CloudConfig.ets](app/entry/src/main/ets/service/CloudConfig.ets)：

   ```ts
   baseUrl: string = 'http://192.168.1.100:8080'; // 改成运行服务端电脑的局域网 IP
   ```

   模拟器可用 `10.0.2.2`，已内置为备用地址自动探测。**不要填 localhost**。
3. File → Project Structure → Signing Configs 勾选自动签名，选择你的调试设备。
4. 运行。用演示账号 `13800138000` + 验证码 `123456` 登录。

> `entry/src/main/resources/base/profile/network_config.json` 已放行 HTTP 明文访问；
> 若改为 HTTPS 或其它域名，同步修改该文件。

### 5. 语音模块（可选）

`docs/yuyin/jx_firm/` 内含 SU-03T 固件 `jx_su_03t_release.bin`、串口协议实现与唤醒词配置
`安居鹤_20261101001.json`。烧录与配置步骤见 [docs/Z3-华为云与语音模块配置指南.md](docs/Z3-华为云与语音模块配置指南.md)。

## 配置占位符一览

仓库中所有敏感值均已替换为占位符，使用时请逐一替换：

| 占位符 | 含义 | 出现位置 |
| --- | --- | --- |
| `YourWiFiSSID` / `YourWiFiPassword` | 现场 WiFi | `device/iot_smart_home_example.c` |
| `demo_device_01` | 设备 ID | 固件、服务端、数据库、文档 |
| `YourDeviceSecret` | 设备密钥 | `device/include/iot_identity.h` |
| `your-instance-id` | IoTDA 实例 ID | `device/src/iot.c`、配置模板 |
| `192.168.1.100` | 服务端局域网地址 | `app/.../CloudConfig.ets`、`module.json5`、`network_config.json` |
| `13800138000` | 演示手机号 | 数据库种子、App 演示配置 |
| `MYSQL_ROOT_PASSWORD` | MySQL 密码（环境变量） | `db/add_comments.py` |

## 文档索引

| 文档 | 内容 |
| --- | --- |
| [device/README_zh.md](device/README_zh.md) | 南向硬件设计、接线、云平台物模型、串口日志 |
| [docs/Z3-华为云与语音模块配置指南.md](docs/Z3-华为云与语音模块配置指南.md) | 华为云 IoTDA 与 SU-03T 语音模块配置 |
| [docs/北向服务端配置/README.md](docs/北向服务端配置/README.md) | 服务端配置文件说明与三类凭证获取 |
| [docs/e2e-selftest-report.md](docs/e2e-selftest-report.md) | 端到端自测记录 |
| [docs/patches/fw-patch/](docs/patches/fw-patch/) | 在 SDK 示例基础上新增告警队列、可燃气体、跌倒等改动的前后对照 |
| [docs/ui/index-anjuhe-blue.html](docs/ui/index-anjuhe-blue.html) | 可独立预览的 App 界面演示（`start-server.bat` 一键启动） |

## 安全说明

- 仓库不含任何真实凭据：WiFi、设备密钥、华为云 AK/SK、AMQP 接入凭证、数据库密码、JWT 密钥
  均由占位符或环境变量提供。
- `application-local.yml`、`local.properties`、签名证书（`*.p12` / `*.cer` / `*.keystore`）
  均在 `.gitignore` 中，不会被提交。
- 云平台截图中的设备 ID 与资源空间已打码；App 截图使用虚构演示数据。
- 演示模式的固定验证码 `123456` 仅用于本地演示，生产环境请接入短信服务商并关闭演示种子
  （`app.demo.seed-enabled=false`）。

## 来源与许可

- 南向固件基于 iSoftStone Education 的
  [txsmartropenharmony](https://gitee.com/isoh_edu/txsmartropenharmony) SDK 示例扩展，
  遵循 Apache License 2.0。
- 北向 App、服务端、数据库脚本与文档由「安居鹤」项目编写，同样以 Apache-2.0 发布。
- 详见 [LICENSE](LICENSE)。

## 已知限制

- 答辩/演示用途，未做生产级压测、多租户隔离与审计。
- App 与服务端之间使用 HTTP 明文，生产部署应配置 TLS 与域名。
- 固定验证码、演示种子账号仅适用于本地体验。
