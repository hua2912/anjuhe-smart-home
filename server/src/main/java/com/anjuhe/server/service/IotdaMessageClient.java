package com.anjuhe.server.service;

import java.util.UUID;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.huaweicloud.sdk.core.auth.BasicCredentials;
import com.huaweicloud.sdk.core.auth.ICredential;
import com.huaweicloud.sdk.core.exception.ServiceResponseException;
import com.huaweicloud.sdk.iotda.v5.IoTDAClient;
import com.huaweicloud.sdk.iotda.v5.model.CreateMessageRequest;
import com.huaweicloud.sdk.iotda.v5.model.CreateMessageResponse;
import com.huaweicloud.sdk.iotda.v5.model.DeviceMessageRequest;

/**
 * IoTDA「消息下发」客户端（应用侧 REST）。
 *
 * <h3>为什么走 messages 而不是 commands</h3>
 * 命令下发（{@code /commands}）要求产品物模型里<b>先定义</b> service_id + command_name，
 * 否则 IoTDA 直接拒绝；而「消息下发」只要设备订阅了
 * {@code $oc/devices/{id}/sys/messages/down} 就能收，**不用改物模型**
 * —— 物模型一改，影子、AMQP 转发、App 三处都要跟着提心吊胆。
 *
 * <h3>为什么用官方 SDK 而不是手写签名</h3>
 * 手写 {@code SDK-HMAC-SHA256} 时，CanonicalRequest 少一个换行 / header 大小写差一点，
 * 得到的都是同一句 401 {@code verify ak sk signature fail}，看不出错在哪。
 * 这类「签名玄学」不值得在业务代码里复现一遍，官方 SDK 一次就对。
 *
 * <h3>未配置时</h3>
 * 缺 project-id / ak / sk 时 {@link #available()} 为 false，调用方把工单标成 QUEUED，
 * 明确告诉用户「期望值已保存，但下发通道没配」—— 不假装成功。
 */
@Service
public class IotdaMessageClient {

    private static final Logger log = LoggerFactory.getLogger(IotdaMessageClient.class);

    private final boolean configured;
    private final IoTDAClient client;
    private final ObjectMapper json;
    private final String instanceId;
    private final String endpoint;

    public IotdaMessageClient(@Value("${huaweicloud.iotda.ak:}") String ak,
                              @Value("${huaweicloud.iotda.sk:}") String sk,
                              @Value("${huaweicloud.iotda.project-id:}") String projectId,
                              @Value("${huaweicloud.iotda.region:cn-north-4}") String region,
                              @Value("${huaweicloud.iotda.instance-id:}") String instanceId,
                              ObjectMapper json) {
        this.json = json;
        String a = ak == null ? "" : ak.trim();
        String s = sk == null ? "" : sk.trim();
        String p = projectId == null ? "" : projectId.trim();
        String r = region == null || region.isBlank() ? "cn-north-4" : region.trim();
        String inst = instanceId == null ? "" : instanceId.trim();
        this.instanceId = inst.isEmpty() ? null : inst;

        if (a.isEmpty() || s.isEmpty() || p.isEmpty()) {
            this.configured = false;
            this.client = null;
            this.endpoint = "";
            log.info("IoTDA 消息下发未配置（缺 ak/sk/project-id），阈值只存期望值");
        } else {
            // 应用侧 REST 域名恒为共享版地址；**实例 ID 只放进 Instance-Id 头**。
            // 踩过的两个坑：
            //  1) 把实例 ID 拼进域名（{id}.st1.iotda-app...）→ 401 IOTDA.000002，
            //     因为 st1.iotda-app 那套域名是给 AMQP(5671) 用的，REST 打过去网关直接拒；
            //  2) 不带 Instance-Id 打标准版实例 → 403 IOTDA.000021「未订阅 IoTDA」，
            //     这句是误导文案，真实原因是「没告诉网关要访问哪个实例」。
            this.endpoint = "https://iotda." + r + ".myhuaweicloud.com";
            ICredential auth = new BasicCredentials().withAk(a).withSk(s).withProjectId(p);
            this.client = IoTDAClient.newBuilder()
                    .withCredential(auth)
                    .withEndpoint(this.endpoint)
                    .build();
            this.configured = true;
            log.info("IoTDA 消息下发已启用：endpoint={} project={} instance={}",
                    this.endpoint, mask(p), this.instanceId == null ? "(共享版)" : this.instanceId);
        }
    }

    /** 当前使用的应用侧地址，排障时直接看日志或 App 提示 */
    public String endpoint() {
        return endpoint;
    }

    public boolean available() {
        return configured;
    }

    /**
     * 给设备下发一条自定义消息（设备在 messages/down 收到同内容）。
     *
     * @param payloadJson 业务 JSON，例如 {"tempHigh":"40.0",...}
     * @return null 表示 IoTDA 已受理；非 null 是给用户看的中文失败原因
     */
    public String send(String deviceId, String name, String payloadJson) {
        if (!configured) {
            return "下发通道未配置（缺 IoTDA project-id / AK / SK）";
        }
        try {
            // message 用字符串：IoTDA 的 payload_format 只认 standard / raw，
            // 传 "json" 会 400。字符串原样送到设备，固件自己 cJSON_Parse，
            // 不做二次序列化猜测（对象被包一层还是拍平，两种都见过）。
            DeviceMessageRequest body = new DeviceMessageRequest()
                    .withMessageId(UUID.randomUUID().toString())
                    .withName(name)
                    .withMessage(payloadJson);
            CreateMessageRequest req = new CreateMessageRequest()
                    .withDeviceId(deviceId)
                    .withBody(body);
            if (instanceId != null) {
                // 标准版/专业版要求带实例标识；共享版带了也无害
                req.withInstanceId(instanceId);
            }
            CreateMessageResponse resp = client.createMessage(req);
            log.info("阈值消息已下发 device={} name={} messageId={}",
                    deviceId, name, resp.getMessageId());
            return null;
        } catch (ServiceResponseException e) {
            // 这三类必须给不同人话，否则用户只能对着一串英文猜
            int status = e.getHttpStatusCode();
            String err;
            if (status == 401) {
                err = "IoTDA 401：AK/SK 与实例不在同一账号，或密钥已失效";
            } else if ("IOTDA.001006".equals(e.getErrorCode())) {
                // 本例最终卡在这：能进业务层，但该身份在实例下看不到任何资源空间
                err = "IoTDA 001006：这把 AK 在实例下没有任何资源空间（不属于该实例所属账号，或该 IAM 用户未获 IoTDA 授权）";
            } else if (status == 403) {
                err = "IoTDA 403：该账号未开通 IoTDA，或这把密钥没有 IoTDA 权限";
            } else if (status == 404) {
                err = "IoTDA 404：该实例下找不到设备 " + deviceId;
            } else {
                err = "IoTDA " + status + "：" + e.getErrorMsg();
            }
            log.warn("阈值下发失败 device={} status={} code={} msg={} endpoint={}",
                    deviceId, status, e.getErrorCode(), e.getErrorMsg(), endpoint);
            return err;
        } catch (Exception e) {
            log.warn("阈值下发异常 device={}：{}", deviceId, e.toString());
            return "下发异常：" + e.getMessage();
        }
    }

    private static String mask(String s) {
        return s.length() <= 6 ? "***" : s.substring(0, 4) + "…" + s.substring(s.length() - 4);
    }
}
