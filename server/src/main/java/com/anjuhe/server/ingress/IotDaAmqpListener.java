package com.anjuhe.server.ingress;

import javax.jms.Connection;
import javax.jms.ExceptionListener;
import javax.jms.JMSException;
import javax.jms.Message;
import javax.jms.MessageConsumer;
import javax.jms.Session;

import org.apache.qpid.jms.JmsConnection;
import org.apache.qpid.jms.JmsConnectionFactory;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import com.fasterxml.jackson.databind.ObjectMapper;

import jakarta.annotation.PostConstruct;
import jakarta.annotation.PreDestroy;

/**
 * IoTDA 服务端订阅（AMQP 1.0）消费端。
 *
 * <p>链路：设备 --MQTT--> IoTDA --数据转发规则--> AMQP 队列 --> 这里 --> {@link IotDaIngestService}
 *
 * <p><b>为什么是 Qpid JMS 而不是 rabbitmq amqp-client</b>：
 * 华为云服务端订阅<b>只支持 AMQP 1.0</b>。rabbitmq 客户端是 0-9-1，
 * 连上去会直接抛 {@code MalformedFrameException: AMQP protocol version mismatch;
 * we are version 0-9-1, server sent signature 3,1,0,0}，且在服务端看不出任何原因。
 * 这不是配置问题，换参数永远连不上，只能换客户端。
 *
 * <p><b>认证不是直接把 accessKey 当用户名</b>：用户名要按华为云格式拼
 * {@code accessKey={ak}|timestamp={毫秒}}，标准版/企业版实例还要追加
 * {@code |instanceId={实例ID}}；密码就是 accessCode。
 *
 * <p>其它必须知道的点：
 * <ul>
 *   <li>AMQP 是<b>服务端主动出站</b>，本机不需要公网 IP、不用端口映射；</li>
 *   <li>5671 是 TLS，{@code host} 只填域名不带 {@code amqps://}；</li>
 *   <li>控制台必须先建「数据转发规则」把<b>属性上报</b>和<b>设备消息</b>都转到这个队列，
 *       否则连上也是空队列 —— 这是最常见的"连上了但没数据"。</li>
 * </ul>
 *
 * <p>配置不全（缺 host / queue / 凭证）时只打一行 warn 就跳过，不影响其它接口，
 * 所以现场断网也能靠 /api/mock/report 演示。
 */
@Component
public class IotDaAmqpListener {

    private static final Logger log = LoggerFactory.getLogger(IotDaAmqpListener.class);

    private final IotDaIngestService ingest;
    private final ObjectMapper json;

    private final boolean enabled;
    private final String host;
    private final int port;
    private final String queueName;
    private final String accessKey;
    private final String accessCode;
    private final String instanceId;
    private final boolean useSsl;
    private final long reconnectDelayMs;

    private volatile boolean running;
    private volatile boolean broken;
    private Thread worker;
    private Connection connection;
    private Session session;

    public IotDaAmqpListener(IotDaIngestService ingest, ObjectMapper json,
                             @Value("${huaweicloud.iotda.amqp.enabled:false}") boolean enabled,
                             @Value("${huaweicloud.iotda.amqp.host:}") String host,
                             @Value("${huaweicloud.iotda.amqp.port:5671}") int port,
                             @Value("${huaweicloud.iotda.amqp.queue-name:}") String queueName,
                             @Value("${huaweicloud.iotda.amqp.access-key:}") String accessKey,
                             @Value("${huaweicloud.iotda.amqp.access-code:}") String accessCode,
                             @Value("${huaweicloud.iotda.amqp.instance-id:}") String instanceId,
                             @Value("${huaweicloud.iotda.amqp.use-ssl:true}") boolean useSsl,
                             @Value("${huaweicloud.iotda.amqp.reconnect-delay-ms:5000}") long reconnectDelayMs) {
        this.ingest = ingest;
        this.json = json;
        this.enabled = enabled;
        this.host = host;
        this.port = port;
        this.queueName = queueName;
        this.accessKey = accessKey;
        this.accessCode = accessCode;
        this.instanceId = instanceId;
        this.useSsl = useSsl;
        this.reconnectDelayMs = reconnectDelayMs;
    }

    /**
     * 启动消费线程。配置不全时<b>只告警、不启动</b>：让服务端在没配 IoTDA 的环境
     * （如答辩现场只用 mock 上报）也能正常起来，不因为一个可选组件缺失而整个启动失败。
     */
    @PostConstruct
    public void start() {
        if (!enabled) {
            log.info("IoTDA AMQP 未启用（huaweicloud.iotda.amqp.enabled=false）");
            return;
        }
        if (blank(host) || host.startsWith("TODO")
                || blank(queueName) || queueName.startsWith("TODO")
                || blank(accessKey) || blank(accessCode)) {
            log.warn("IoTDA AMQP 配置不完整，已跳过启动。缺：{}", missing());
            log.warn("→ 需要 host（总览-接入信息-AMQP连接参数）与 queue-name（规则-数据转发-转发目标），"
                    + "填进 application-local.yml 后重启");
            return;
        }
        running = true;
        worker = new Thread(this::loop, "iotda-amqp");
        worker.setDaemon(true);
        worker.start();
        log.info("IoTDA AMQP（1.0）消费线程已启动，目标 {}:{} 队列 {}", host, port, queueName);
    }

    /**
     * 优雅停机：先置 {@code running=false} 让 loop 自然退出，再断连接、打断阻塞中的 receive。
     * 顺序不能反——只 close 不置标志的话，loop 会在异常分支里重连回来，停机变成重连。
     */
    @PreDestroy
    public void stop() {
        running = false;
        closeQuietly();
        if (worker != null) {
            worker.interrupt();
        }
    }

    /**
     * 消费主循环：连上就收，断了等一会儿再来，直到 {@code running=false}。
     *
     * <p>固定间隔重连、不做指数退避：故障时每 5 秒一条日志，运维能看出"还在重试"；
     * 代价是 IoTDA 长时间不可用时日志偏吵（生产应改成退避 + 抖动）。
     */
    private void loop() {
        while (running) {
            try {
                connectAndConsume();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            } catch (Exception e) {
                log.warn("AMQP 断开：{} —— {} 毫秒后重连", rootMessage(e), reconnectDelayMs);
            }
            closeQuietly();
            if (!running) {
                return;
            }
            try {
                Thread.sleep(reconnectDelayMs);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
        }
    }

    /**
     * 建立一次连接并持续消费，直到连接断开或收到停机信号。
     *
     * <p>末尾那 1 秒一次的心跳轮询是必须的：JMS 的 receive 不会因为对端静默而返回，
     * 只能靠 {@code isConnected()} 主动发现"连接看着还在、其实已经死了"——
     * 否则一次网络闪断就会让消费线程永远挂在那里，日志上看不出任何异常。
     */
    private void connectAndConsume() throws Exception {
        broken = false;

        JmsConnectionFactory factory = new JmsConnectionFactory(amqpUser(), accessCode, connectionUrl());

        connection = factory.createConnection();
        connection.setExceptionListener(new ExceptionListener() {
            @Override
            public void onException(JMSException e) {
                broken = true;
                log.warn("AMQP 连接异常：{}", rootMessage(e));
            }
        });
        connection.start();

        session = connection.createSession(false, Session.AUTO_ACKNOWLEDGE);
        MessageConsumer consumer = session.createConsumer(session.createQueue(queueName));
        consumer.setMessageListener(this::onMessage);

        log.info("IoTDA AMQP 已连接 {}:{}（TLS={}），开始消费队列 {}", host, port, useSsl, queueName);

        // 连接断了就退出，交回 loop() 重连
        while (running && !broken && isConnected()) {
            Thread.sleep(1000);
        }
        if (running) {
            log.warn("AMQP 连接已关闭，准备重连");
        }
    }

    /**
     * 华为云 AMQP 的认证用户名格式，三个字段用 {@code |} 分隔。
     * timestamp 参与签名校验但容差较宽，用当前毫秒即可。
     */
    private String amqpUser() {
        StringBuilder sb = new StringBuilder()
                .append("accessKey=").append(accessKey)
                .append("|timestamp=").append(System.currentTimeMillis());
        if (!blank(instanceId)) {
            sb.append("|instanceId=").append(instanceId);
        }
        return sb.toString();
    }

    private String connectionUrl() {
        String scheme = useSsl ? "amqps" : "amqp";
        return scheme + "://" + host + ":" + port
                + "?amqp.vhost=default"
                + "&amqp.saslMechanisms=PLAIN"
                + "&amqp.idleTimeout=60000"
                + "&amqp.maxFrameSize=10485760";
    }

    private void onMessage(Message message) {
        try {
            String body = message.getBody(String.class);
            if (body == null || body.isBlank()) {
                return;
            }
            ingest.handle(json.readTree(body));
        } catch (Exception e) {
            // 不重投：坏报文体反复投递只会无限循环，还会堵住后面的消息
            log.error("AMQP 报文处理失败，已丢弃：{}", e.toString());
        }
    }

    private boolean isConnected() {
        if (connection instanceof JmsConnection jmsConn) {
            return jmsConn.isConnected();
        }
        return true;
    }

    private String missing() {
        StringBuilder sb = new StringBuilder();
        if (blank(host) || host.startsWith("TODO")) {
            sb.append("host ");
        }
        if (blank(queueName) || queueName.startsWith("TODO")) {
            sb.append("queue-name ");
        }
        if (blank(accessKey)) {
            sb.append("access-key ");
        }
        if (blank(accessCode)) {
            sb.append("access-code ");
        }
        return sb.toString().trim();
    }

    private void closeQuietly() {
        try {
            if (session != null) {
                session.close();
            }
        } catch (Exception ignored) {
            // 关闭失败无所谓
        }
        try {
            if (connection != null) {
                connection.close();
            }
        } catch (Exception ignored) {
            // ignore
        }
        session = null;
        connection = null;
    }

    private static boolean blank(String s) {
        return s == null || s.isBlank();
    }

    private static String rootMessage(Throwable t) {
        Throwable cur = t;
        while (cur.getCause() != null && cur.getCause() != cur) {
            cur = cur.getCause();
        }
        String m = cur.getMessage();
        return cur.getClass().getSimpleName() + (m == null ? "" : "：" + m);
    }
}
