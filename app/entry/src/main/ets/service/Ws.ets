/**
 * WebSocket 实时推送客户端（服务端《北向接口设计.md》§10.2）。
 *
 * <h3>为什么要有它</h3>
 * 告警的「待处置窗口」只有十几秒（K3 按下再解除，实测 13~43 秒），
 * 纯轮询要么把服务端打爆（1 秒一次），要么必然错过 ALERTING 那一刻 ——
 * 这正是「按了 K3 不弹窗」的根因。推送是唯一能既实时又不费服务端的办法。
 *
 * <h3>三条设计约束</h3>
 * <ol>
 *   <li><b>推送只带"发生了什么"，不带内容</b>：服务端故意不在 shadow.updated 里放读数
 *       （避免越权字段从 ws 漏出去）。所以这里收到消息后<b>只触发一次既有拉取</b>，
 *       不自己拼界面数据 —— 解析与渲染逻辑仍然只有一份。</li>
 *   <li><b>轮询不能删</b>：推送是"加速"，不是"可靠投递"。进程被杀、网络切换、
 *       服务端重启都会丢消息，轮询是兜底。连上推送后轮询间隔调大即可。</li>
 *   <li><b>心跳必须双向</b>：中间网络设备（NAT / 运营商）会静默回收空闲长连接，
 *       表现为"界面再也不刷新，但看不出断线"。客户端 25 秒发一次 ping，
 *       超过 70 秒没收到任何消息就判定死了并重连。</li>
 * </ol>
 */
import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { currentToken, resolveHttpBase } from './Api';

/** 服务端下发的消息体；字段全是可选 —— 不同 type 带的 payload 不同 */
interface WsPayload {
  online?: boolean;
  lastSeenAt?: string;
  date?: string;
  source?: string;
}

interface WsMessage {
  type?: string;
  deviceId?: string;
  eventId?: number;
  /** alert.created 会带告警类型（如 DEVICE_OFFLINE），上层据此决定要不要刷全量 */
  alertType?: string;
  ts?: string;
  payload?: WsPayload;
}

/** 收到一条业务消息（已排除 ping / pong） */
export type WsHandler = (type: string, deviceId: string, alertType: string) => void;

/** 心跳与重连的节奏（毫秒） */
const PING_MS: number = 25000;
/** 超过这么久没收到任何消息就认为连接已死（含服务端 30 秒一次的 ping 余量） */
const SILENT_MS: number = 70000;
const RETRY_MIN_MS: number = 3000;
const RETRY_MAX_MS: number = 30000;

export class Realtime {
  private sock: webSocket.WebSocket | null = null;
  private handler: WsHandler | null = null;
  private pingTimer: number = -1;
  private retryTimer: number = -1;
  private retryMs: number = RETRY_MIN_MS;
  private lastMsgMs: number = 0;
  /** 主动停止（退出登录 / 离开页面）后不再重连 */
  private stopped: boolean = true;
  /** 建连中：close 与 error 可能连着来，别重复开 */
  private connecting: boolean = false;
  private connected: boolean = false;

  isConnected(): boolean {
    return this.connected;
  }

  /** 开始接收。已登录才有 token，未登录时由调用方负责先登录 */
  start(handler: WsHandler): void {
    this.handler = handler;
    this.stopped = false;
    this.open();
  }

  /** 停止并断开；之后不会再自动重连 */
  stop(): void {
    this.stopped = true;
    this.connected = false;
    this.connecting = false;
    if (this.pingTimer >= 0) {
      clearInterval(this.pingTimer);
      this.pingTimer = -1;
    }
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
    const s: webSocket.WebSocket | null = this.sock;
    this.sock = null;
    if (s !== null) {
      s.close().then(() => {
      }).catch((e: Error) => {
        // 已经断开了，不必处理
      });
    }
  }

  // ---------------- 建连 ----------------

  private open(): void {
    if (this.stopped || this.connecting || this.connected) {
      return;
    }
    const token: string = currentToken();
    if (token === '') {
      // 还没登录：等调用方登录后再 start，不由这里静默重试
      return;
    }
    this.connecting = true;

    resolveHttpBase().then((base: string) => {
      const s: webSocket.WebSocket = webSocket.createWebSocket();
      this.sock = s;

      s.on('open', (err: BusinessError, value: Object) => {
        this.connecting = false;
        this.connected = true;
        this.retryMs = RETRY_MIN_MS;
        this.lastMsgMs = Date.now();
        this.startPing();
      });

      // ⚠️ close 的回调是 AsyncCallback<CloseResult>：只有 (err, value) 两个参数，
      //    写成 (err, code, reason) 编译不过（报 "No overload matches this call"）。
      s.on('message', (err: BusinessError, value: string | ArrayBuffer) => {
        this.lastMsgMs = Date.now();
        const text: string = typeof value === 'string' ? value as string : '';
        if (text === '') {
          return;
        }
        this.onText(text);
      });

      s.on('close', (err: BusinessError, value: webSocket.CloseResult) => {
        this.onDead();
      });

      s.on('error', (err: BusinessError) => {
        this.onDead();
      });

      s.connect(this.toWsUrl(base, token)).then((ok: boolean) => {
        if (!ok) {
          this.onDead();
        }
      }).catch((e: Error) => {
        this.onDead();
      });
    }).catch((e: Error) => {
      // 服务端地址都探不到（没开服务端 / 不在同一网段）：等下一轮重试
      this.connecting = false;
      this.scheduleRetry();
    });
  }

  /** http(s)://host:port → ws(s)://host:port/ws?token=xxx（服务端 WsEndpoint 从 query 取 token） */
  private toWsUrl(base: string, token: string): string {
    let u: string = base;
    if (u.startsWith('https://')) {
      u = 'wss://' + u.substring('https://'.length);
    } else if (u.startsWith('http://')) {
      u = 'ws://' + u.substring('http://'.length);
    }
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u + '/ws?token=' + token;
  }

  /**
   * 收到一帧文本消息。
   *
   * 只做三件事：解析 → 丢掉心跳/控制帧 → 交给 handler 一个 "发生了什么" 的信号。
   * **不在这里渲染、也不把读数写进状态**：推送只带 deviceId 和 type，
   * 数据仍然由 handler 触发一次 REST 拉取。这样权限逻辑只在 REST 一处，不会漏。
   *
   * 解析失败静默 return：服务端可能发裸 "pong" 字符串，不是 JSON，
   * 这属于正常情况，不该打断连接。
   */
  private onText(text: string): void {
    let msg: WsMessage;
    try {
      msg = JSON.parse(text) as WsMessage;
    } catch (e) {
      return;   // 不是 JSON（比如裸 pong），忽略
    }
    const type: string = msg.type === undefined ? '' : msg.type;
    if (type === '' || type === 'pong' || type === 'ping') {
      return;
    }
    const did: string = msg.deviceId === undefined ? '' : msg.deviceId;
    const alertType: string = msg.alertType === undefined ? '' : msg.alertType;
    const h: WsHandler | null = this.handler;
    if (h !== null) {
      h(type, did, alertType);
    }
  }

  // ---------------- 心跳 ----------------

  private startPing(): void {
    if (this.pingTimer >= 0) {
      clearInterval(this.pingTimer);
    }
    this.pingTimer = setInterval(() => {
      if (this.stopped) {
        return;
      }
      const silent: number = Date.now() - this.lastMsgMs;
      if (silent > SILENT_MS) {
        // 静默太久：多半是 NAT 把连接回收了，界面上看不出断线，必须主动重连
        const s: webSocket.WebSocket | null = this.sock;
        this.sock = null;
        this.connected = false;
        if (s !== null) {
          s.close().then(() => {
          }).catch((e: Error) => {
          });
        }
        this.scheduleRetry();
        return;
      }
      const cur: webSocket.WebSocket | null = this.sock;
      if (cur !== null) {
        cur.send('ping').then(() => {
        }).catch((e: Error) => {
          this.onDead();
        });
      }
    }, PING_MS);
  }

  /** 连接不可用：清状态并安排重连（指数退避，最长 30 秒） */
  private onDead(): void {
    this.connected = false;
    this.connecting = false;
    this.sock = null;
    this.scheduleRetry();
  }

  /**
   * 安排一次重连（3 秒起，每次翻倍，30 秒封顶）。
   *
   * 退避是必须的：服务端重启时几百个客户端会在同一毫秒一起重连，
   * 没有退避就是自己对自己发起 SYN 洪水，服务端刚起来又被打挂。
   *
   * `retryTimer >= 0` 去重：close 和 error 事件经常连着来，
   * 不判重会安排两个定时器、建两条连接，然后互相把对方挤掉，表现为"一直连不上"。
   * stopped 时直接返回：登出/换账号后不允许再自动重连，
   * 否则新账号会收到旧账号的推送。
   */
  private scheduleRetry(): void {
    if (this.stopped || this.retryTimer >= 0) {
      return;
    }
    const wait: number = this.retryMs;
    this.retryMs = this.retryMs * 2 > RETRY_MAX_MS ? RETRY_MAX_MS : this.retryMs * 2;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      this.open();
    }, wait);
  }
}

/** 全局唯一实例：一个 App 只该有一条长连接 */
export const REALTIME: Realtime = new Realtime();
