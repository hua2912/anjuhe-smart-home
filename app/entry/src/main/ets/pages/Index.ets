/**
 * 安居鹤 · 独居老人居家安全监测与应急辅助系统（监护人端）
 * ArkTS 实现，对应原型 index-anjuhe-blue.html
 *
 * 结构原则（与原型一致）：
 *   · 状态只有一份（本组件的 @State），界面全部由它推导，UI 不做二次判断
 *   · deriveHomeSafety() 是「家的状态」的唯一真源
 *   · shouldTakeover() 是「整屏接管」的唯一判定
 *   · ACK（我这就联系）与 CLEAR（提交处置结果）永不同屏
 */
import { AppIcon } from '../common/Icons';
import { Theme, themeOf } from '../common/Theme';
import {
  AlertItem, DeviceItem, Disposal, DismissRec, DAY, MIN, TYPE_KEYS,
  typeOf, roleOf, ROLES, fmtClock, fmtRel, fmtTimer, dayKey, isoDate, fmtDateLong
} from '../model/Model';
import { mediaquery } from '@kit.ArkUI';
import { CLOUD } from '../service/CloudConfig';
import { CloudSnapshot, fetchSnapshot } from '../service/Cloud';
import { RealSnapshot, RealBrief, fetchAlerts, fetchReal } from '../service/RealData';
import { REALTIME } from '../service/Ws';
import {
  AlertVo, AccessLogVo, BindingMemberVo, DeviceVo, InvitationVo, PeriodReportVo, SensorVo, StatsItemVo,
  DataRequestAcceptedVo, DataRequestItemVo, ThresholdVo,
  acceptInvitation, ackEvent, addDeviceToAccount, clearEvent, createDelete, createExport,
  declineInvitation, generateBriefing, getDataRequest, getPeriodReport, getThresholds,
  saveThresholds,
  inviteMember, listInvitations, listMembers, listSensors, removeDevice, unbindMember, updateDevice,
  updateElder,
  loginWith, registerWith, requestCode, forgetToken, isLoggedIn
} from '../service/Api';
import { startAlarmVibration, stopAlarmVibration, pulseOnce } from '../service/Vibrate';
import { notifyAlert, cancelAlert } from '../service/Notify';


/* ---------------- 派生数据结构 ---------------- */

class HeroData {
  level: string = 'normal';
  label: string = '当前状态';
  small: boolean = false;
  actions: boolean = false;
  concl: string = '一切正常';
  sub: string = '';
}

class MetricItem {
  label: string = '';
  value: string = '';
  unit: string = '';
  sub: string = '';
  dim: boolean = false;
  mid: boolean = false;
  alarm: boolean = false;   // 红色警示态（可燃气体超限）
  wide: boolean = false;    // 整行宽卡（奇数张时收尾，横向排版）
  tapId: string = '';       // 非空则可点，跳到对应告警详情
}

class DayGroup {
  key: string = '';
  items: AlertItem[] = [];
}

class BriefData {
  offset: number = 0;
  metrics: string[] = [];
  paras: string[] = [];

  constructor(offset: number, metrics: string[], paras: string[]) {
    this.offset = offset;
    this.metrics = metrics;
    this.paras = paras;
  }
}

class OptionItem {
  code: string = '';
  label: string = '';

  constructor(code: string, label: string) {
    this.code = code;
    this.label = label;
  }
}

class MatrixRow {
  key: string;
  name: string;
  status: string;
  statusNote: string;
  alert: string;
  alertNote: string;
  detail: string;

  constructor(key: string, name: string, status: string, statusNote: string,
              alert: string, alertNote: string, detail: string) {
    this.key = key;
    this.name = name;
    this.status = status;
    this.statusNote = statusNote;
    this.alert = alert;
    this.alertNote = alertNote;
    this.detail = detail;
  }
}

class AccessLog {
  t: string;
  who: string;
  what: string;
  flag: boolean;

  constructor(t: string, who: string, what: string, flag: boolean) {
    this.t = t;
    this.who = who;
    this.what = what;
    this.flag = flag;
  }
}

class DevView {
  id: string;
  name: string;
  room: string;
  note: string;
  state: string;
  custom: boolean;

  constructor(id: string, name: string, room: string, note: string, state: string, custom: boolean) {
    this.id = id;
    this.name = name;
    this.room = room;
    this.note = note;
    this.state = state;
    this.custom = custom;
  }
}

class CollectItem {
  id: string;
  name: string;
  note: string;
  icon: string;
  use: string;
  keep: string;
  who: string;

  constructor(id: string, name: string, note: string, icon: string, use: string, keep: string, who: string) {
    this.id = id;
    this.name = name;
    this.note = note;
    this.icon = icon;
    this.use = use;
    this.keep = keep;
    this.who = who;
  }
}

class TlNode {
  title: string;
  sub: string;
  kind: string;
  future: boolean;

  constructor(title: string, sub: string, kind: string, future: boolean = false) {
    this.title = title;
    this.sub = sub;
    this.kind = kind;
    this.future = future;
  }
}

/* ---------------- 页面 ---------------- */

@Entry
@Component
struct Index {
  /* ---------- 主题 ---------- */
  @State themeMode: string = 'auto';       // auto | light | dark
  @State systemDark: boolean = false;

  /* ---------- 会话 / 导航 ---------- */
  // 默认未登录：真正的登录态由持久化的 token 决定（aboutToAppear 里恢复）
  @State loggedIn: boolean = false;
  @State route: string = 'home';
  @State tab: string = 'home';
  @State backTo: string = 'me';
  @State role: string = 'guardian';
  @State forceForbidden: boolean = false;

  /* ---------- 告警 ---------- */
  @State alerts: AlertItem[] = [];
  @State detailId: string = '';
  @State resultId: string = '';
  @State alertsSeg: string = 'todo';
  @State heroLater: boolean = false;
  @State takeoverId: string = '';
  @State calling: boolean = false;

  /* ---------- 场景开关 ---------- */
  @State gatewayOffline: boolean = false;
  @State sensorOffline: boolean = false;
  @State lowBattery: boolean = false;
  @State appOffline: boolean = false;
  /** 单个传感器离线时看板上的居中提示（只对家属、只在看板） */
  @State sensorPopup: boolean = false;

  /* ---------- 服务端实时数据 ---------- */
  @State cloud: CloudSnapshot = new CloudSnapshot();
  @State cloudBusy: boolean = false;
  /** 最近一次同步失败的原因；空串表示上次成功 */
  @State cloudError: string = '';
  /** 同步失败但手上还有上一次成功的数据，这时不清空界面，只标记「可能延迟」 */
  @State cloudStale: boolean = false;
  private cloudTimer: number = -1;

  /* ---------- 服务端真实数据（设备 / 告警 / 简报 / 统计 / 访问记录） ---------- */
  /** 全量快照：每次刷新整体替换，界面直接读，不在这里做二次判断 */
  @State real: RealSnapshot = new RealSnapshot();
  @State realBusy: boolean = false;
  @State realErr: string = '';
  private realTimer: number = -1;

  /** 告警快轮询。全量 60 秒一次，但告警窗口只有十几秒，必须单独快拉 */
  private alertTimer: number = -1;
  private alertBusy: boolean = false;

  /* ---------- WebSocket 推送（service/Ws.ets） ---------- */
  /**
   * 推送合并：同类事件 1.2 秒内只拉一次。
   * 设备 10 秒一报、抖动时会连着来好几条 shadow.updated，
   * 不合并会把刚调大的轮询间隔又变回"高频轰炸"。
   */
  private lastAlertPushMs: number = 0;
  private lastCloudPushMs: number = 0;
  private lastRealPushMs: number = 0;
  /** 外部传感器 10 秒一报，单独一路合并：刷传感器清单很轻，不该拖上整份 real */
  private lastSensorPushMs: number = 0;
  /** 合并窗口内被丢掉的那些，补一次尾巴，保证最后一次状态一定被拉到。
   *  必须用数组：一次上下线会同时触发 cloud + real 两种拉取，
   *  只记一个字符串会丢掉其中一种。 */
  private tailTimer: number = -1;
  private tailKinds: string[] = [];
  /**
   * 已经「登记过」的告警 serverId。
   * 用途只有一个：判断哪条是**这次新到**的 —— 只有新到的才拉起整屏，
   * 否则 60 秒全量刷新会把同一条 SOS 反复弹一遍。
   */
  private knownAlertIds: Set<number> = new Set<number>();
  /** 首帧是否已完成登记；首帧里已有的历史告警一律静默，不弹整屏 */
  private alertBaseline: boolean = false;
  /**
   * 「现场已解除但仍没人处置」的告警只轻提示一次（顶部条 + 一次短震），
   * 用 serverId 记账，避免 3 秒轮询反复骚扰。
   */
  @State noticeId: string = '';
  private announcedClearedIds: Set<number> = new Set<number>();
  /** 简报自动生成只试一次，避免每分钟重复打 generate 接口 */
  private briefKicked: boolean = false;

  /* ---------- 表单 ---------- */
  @State formCode: string = '';
  @State formActual: string = '';
  @State formNote: string = '';
  @State correctMode: boolean = false;

  /* ---------- 抽屉 ---------- */
  @State drawer: string = '';
  /* ---------- 消息通知（按类型两项开关） ---------- */
  @State demoFab: boolean = true;
  /* 消息通知开关按角色分别保存：同一个人切到别的角色，两边的设置互不影响 */
  @State notifyGuardianTask: boolean = true;
  @State notifyGuardianUrgent: boolean = true;
  @State notifyGridTask: boolean = true;
  @State notifyGridUrgent: boolean = true;
  @State notifyPropertyTask: boolean = true;
  @State notifyPropertyUrgent: boolean = true;

  /* ---------- 简报 ---------- */
  @State briefSource: string = 'llm';
  @State briefIndex: number = 0;
  @State statsRange: string = '7d';

  /* ---------- 隐私 ---------- */
  @State privacyView: string = 'main';
  @State collectOpen: string = '';
  @State deleteFrom: string = '';
  @State deleteTo: string = '';
  @State deleteWord: string = '';
  @State deleteDone: boolean = false;
  @State exportDone: boolean = false;
  @State exportFmt: string = 'json';
  @State consentRevoke: boolean = false;

  /* ---------- 数据工单（真的异步：POST 202 → 轮询 status） ---------- */
  @State exportBusy: boolean = false;
  @State exportRequestId: string = '';
  @State exportStatus: string = '';
  @State exportMsg: string = '';
  @State deleteBusy: boolean = false;
  @State deleteRequestId: string = '';
  @State deleteStatus: string = '';
  @State deleteMsg: string = '';

  /* ---------- 设备阈值（温度 / 湿度 / 可燃气） ---------- */
  @State thrTemp: string = '';
  @State thrHumi: string = '';
  @State thrGas: string = '';
  @State thr: ThresholdVo | null = null;
  @State thrBusy: boolean = false;
  @State thrErr: string = '';
  @State thrMsg: string = '';

  /* ---------- 周报 / 月报 ---------- */
  @State reportMode: string = 'weekly';
  @State report: PeriodReportVo | null = null;
  @State reportBusy: boolean = false;
  @State reportErr: string = '';

  /* ---------- 设备 ---------- */
  @State devices: DeviceItem[] = [];
  @State deviceName: string = '';
  @State deviceRoom: string = '客厅';
  @State deviceErr: string = '';
  @State deviceAddOpen: boolean = false;
  @State deviceDelId: string = '';
  /** 添加设备时要填的真实 deviceId（服务端凭它建立绑定） */
  @State deviceNewId: string = '';
  @State deviceBusy: boolean = false;
  /** 当前开发板下挂的传感器（服务端按上报自动建档，客户端只能改名/位置） */
  @State sensors: SensorVo[] = [];

  /* ---------- 设备改名（已添加的设备） ---------- */
  @State deviceEditId: string = '';
  @State deviceEditName: string = '';
  @State deviceEditRoom: string = '客厅';
  @State deviceEditErr: string = '';
  @State deviceEditBusy: boolean = false;

  /* ---------- 多设备 ---------- */
  /**
   * 当前正在查看的设备。空 = 尚未选择，用配置值或账号下第一台。
   * 网格员 / 物业会同时照看多台，全部数据（告警 / 影子 / 简报）都跟着这台走。
   */
  @State activeDeviceId: string = '';

  /* ---------- 成员与邀请（服务端绑定关系的直接呈现，不做本地假设） ---------- */
  @State invitations: InvitationVo[] = [];
  @State members: BindingMemberVo[] = [];
  @State inviteOpen: boolean = false;
  @State invitePhone: string = '';
  @State inviteRole: string = 'GUARDIAN';
  @State inviteBusy: boolean = false;
  @State memberMsg: string = '';

  /* ---------- 筛选 ---------- */
  @State filterRange: string = 'all';
  @State filterType: string = 'all';
  @State filterOpen: boolean = false;

  /* ---------- 登录 ---------- */
  @State loginMode: string = 'login';
  @State loginPhone: string = '';
  @State loginCode: string = '';
  @State loginName: string = '';
  @State loginRole: string = '';
  /**
   * 注册时自选的身份，**只用于文案**（告诉用户「你以网格员身份注册，但还没被邀请」）。
   * 权限判定永远只看服务端下发的 device.role —— 自选身份参与鉴权就是越权入口。
   */
  @State wantedRole: string = '';
  /* 注册页：身份不同，要填的东西也不同 */
  @State loginDevId: string = '';     // 家属：绑定的设备 ID
  @State loginAddr: string = '';      // 家属：老人住址（楼栋门牌）
  @State loginCommunity: string = ''; // 家属：所在小区（住址第一段，上门必需）
  @State loginUnit: string = '';      // 网格员 / 物业：所属单位
  @State myUnit: string = '';         // 已登录账号的所属单位（注册时填的）
  /* ---------- 个人信息 ---------- */
  // 账号信息全部来自服务端 /users/me（昵称 + 脱敏手机号），初始留空不放演示值
  @State myName: string = '';
  @State myPhone: string = '';
  @State myAddr: string = '';
  @State avatarStyle: string = '';
  @State pfEdit: string = '';         // avatar | name | phone | address
  @State pfDraft: string = '';
  @State pfErr: string = '';
  @State pfUnitAdding: boolean = false;
  @State pfUnitDraft: string = '';
  @State unitOptions: string[] = [];  // 当前身份可选的单位列表
  @State unitOpen: boolean = false;
  @State unitAdding: boolean = false;
  @State unitDraft: string = '';
  @State unitErr: string = '';
  @State loginErr: string = '';
  /** 正在等服务端返回，防重复点击 */
  @State loginBusy: boolean = false;
  @State codeSent: boolean = false;
  /** 重新发码的冷却秒数（服务端同号 60 秒一条，提前告知，别让用户以为卡住了） */
  @State codeWait: number = 0;

  /* ---------- 时间 ---------- */
  @State nowMs: number = Date.now();
  @State pulseOn: boolean = false;

  /* ---------- 非渲染态 ---------- */
  private dismiss: Map<string, DismissRec> = new Map<string, DismissRec>();
  private scroller: Scroller = new Scroller();
  private timerId: number = -1;
  private listener: mediaquery.MediaQueryListener | null = null;

  /* ============================================================
     生命周期
     ============================================================ */
  aboutToAppear(): void {
    // ⚠️ 不再 seedAlerts()/seedDevices()：那两份是原型写死的数据（源头 ui/data/app-data.json）。
    //    现在全部来自服务端，拉不到就是空的，绝不拿假数据顶上。
    this.alerts = [];
    this.devices = [];
    this.deleteFrom = isoDate(Date.now() - 30 * DAY);
    this.deleteTo = isoDate(Date.now() - 1 * DAY);
    this.listener = mediaquery.matchMediaSync('(prefers-color-scheme: dark)');
    this.systemDark = this.listener.matches;
    this.listener.on('change', (r: mediaquery.MediaQueryResult) => {
      this.systemDark = r.matches;
      this.nowMs = Date.now();
    });

    // 登录态只认持久化的 token：有就进主页，没有就停在登录页。
    // ⚠️ 不要在这里"演示账号自动登录"——服务端验证码 60 秒限流且用过即作废，
    //    后台自动登录会把用户刚获取的验证码吃掉，表现为「验证码已过期，请重新获取」。
    this.loggedIn = isLoggedIn();

    this.timerId = setInterval(() => {
      if (this.needTick()) {
        this.nowMs = Date.now();
        this.pulseOn = !this.pulseOn;
      }
      // 发码冷却倒计时（借用同一个 1 秒心跳，不再多开定时器）
      if (this.codeWait > 0) {
        this.codeWait = this.codeWait - 1;
      }
    }, 1000);

    // 云端：进页面先拉一次，之后按配置轮询
    if (this.loggedIn) {
      this.loadCloud();
    }
    if (CLOUD.enabled && CLOUD.pollMs > 0) {
      this.cloudTimer = setInterval(() => {
        this.loadCloud();
      }, CLOUD.pollMs);
    }

    // 全量真实数据：进页面拉一次，之后 60 秒一次。
    // 不能跟着 5 秒轮询走 —— 6 个接口 × 每分钟 12 次会把服务端和审计表打爆。
    if (this.loggedIn) {
      this.loadReal();
    }
    if (CLOUD.enabled) {
      this.realTimer = setInterval(() => {
        this.loadReal();
      }, 60000);

      // 告警必须单独快拉。全量 60 秒一次，而固件的告警是「按下 ON、再按 OFF」的短区间：
      // 实测 K3 只持续 13~43 秒，60 秒轮询大概率拉到的是 CLEARED，
      // 于是 shouldTakeover 永远不成立 —— 这就是「按 K3 不弹、按跌倒才弹」的直接原因。
      // 现在 alert.created 由 WebSocket 秒级推来，这里从 3 秒放到 8 秒做兜底。
      this.alertTimer = setInterval(() => {
        this.loadAlerts();
      }, 8000);

      if (this.loggedIn) {
        this.startRealtime();
      }
    }
  }

  /**
   * 接 WebSocket 推送。连上后告警 / 影子 / 上下线都是秒级到达。
   *
   * <b>轮询不删</b>：推送不是可靠投递（进程被杀、切网络、服务端重启都会丢），
   * 只把间隔调大做兜底。
   */
  startRealtime(): void {
    REALTIME.start((type: string, deviceId: string, alertType: string) => {
      this.onPush(type, deviceId, alertType);
    });
  }

  /**
   * 收到一条推送。
   *
   * <p>这里<b>不直接改界面</b>：推送只带「发生了什么」（shadow.updated 刻意不带读数，
   * 免得越权字段从 ws 漏出去），所以统一触发一次既有拉取 ——
   * 解析与渲染逻辑仍然只有一份，不会出现「推送走一条渲染路径、轮询走另一条」。
   */
  onPush(type: string, deviceId: string, alertType: string): void {
    if (type === 'alert.created' || type === 'alert.reopened' || type === 'alert.device-cleared') {
      this.pushKind('alerts');
      // DEVICE_OFFLINE 是服务端派生的告警：离线 UI 读的是 real.devices[].online，
      // 只刷告警列表的话界面还会在下一次 60 秒全量刷新前一直显示「在线」。
      if (alertType === 'DEVICE_OFFLINE') {
        this.pushKind('real');
      }
      return;
    }
    if (type === 'shadow.updated') {
      this.pushKind('cloud');
      return;
    }
    if (type === 'device.online.changed') {
      // ⚠️ 关键：deviceOffline() 读的是 this.real.devices（每 60 秒才刷一次），
      //    不是 cloud。只走 loadCloud() 的话推送秒级到了，界面却要再等最多 60 秒
      //    —— 这就是「设备离线后 App 很久才反应过来」的主因。
      //    上下线必须同时刷影子与全量设备列表。
      this.pushKind('cloud');
      this.pushKind('real');
      return;
    }
    if (type === 'briefing.ready') {
      this.pushKind('real');
      return;
    }
    if (type === 'sensor.updated') {
      // 外部独立传感器的心跳（10 秒一次）：只刷传感器清单，
      // 它有自己的在线判定，跟板子在不在线无关，所以不走 cloud/real
      this.pushKind('sensors');
      return;
    }
  }

  /** 同类推送 1.2 秒内合并成一次；被合并掉的那次补一个尾巴，保证拿到最后状态 */
  private pushKind(kind: string): void {
    const now: number = Date.now();
    let last: number = 0;
    if (kind === 'alerts') {
      last = this.lastAlertPushMs;
    } else if (kind === 'cloud') {
      last = this.lastCloudPushMs;
    } else if (kind === 'sensors') {
      last = this.lastSensorPushMs;
    } else {
      last = this.lastRealPushMs;
    }
    if (now - last < 1200) {
      if (this.tailKinds.indexOf(kind) < 0) {
        this.tailKinds.push(kind);
      }
      if (this.tailTimer < 0) {
        this.tailTimer = setTimeout(() => {
          this.tailTimer = -1;
          const kinds: string[] = this.tailKinds;
          this.tailKinds = [];
          for (let i = 0; i < kinds.length; i++) {
            this.runPush(kinds[i]);
          }
        }, 1300);
      }
      return;
    }
    if (kind === 'alerts') {
      this.lastAlertPushMs = now;
    } else if (kind === 'cloud') {
      this.lastCloudPushMs = now;
    } else if (kind === 'sensors') {
      this.lastSensorPushMs = now;
    } else {
      this.lastRealPushMs = now;
    }
    this.runPush(kind);
  }

  private runPush(kind: string): void {
    // ⚠️ loadXxx() 在 busy 时会直接 return（防并发）。推送恰好撞上一次 60 秒全量拉取
    //    就被静默丢掉，然后又得再等 60 秒 —— 这也是「明明推了却很久才变」的一个来源。
    //    撞上就 1.5 秒后补一次，只重试一轮，不与轮询抢资源。
    if (kind === 'alerts') {
      const busy: boolean = this.alertBusy;
      this.loadAlerts();
      if (busy) {
        this.retryPush(kind);
      } else {
        this.pushRetryCount = 0;
      }
      return;
    }
    if (kind === 'cloud') {
      const busy: boolean = this.cloudBusy;
      this.loadCloud();
      if (busy) {
        this.retryPush(kind);
      } else {
        this.pushRetryCount = 0;
      }
      return;
    }
    if (kind === 'sensors') {
      // 传感器清单是单独接口，很轻：只刷这一份，不用把整份 real（设备 + 告警 + 成员）拖下来
      this.loadSensors(this.activeDeviceId);
      return;
    }
    const busy: boolean = this.realBusy;
    this.loadReal();
    if (busy) {
      this.retryPush(kind);
    } else {
      this.pushRetryCount = 0;
    }
  }

  private pushRetryTimer: number = -1;
  /** 最多补 3 次，避免 busy 卡住时每 1.5 秒空转一次 */
  private pushRetryCount: number = 0;

  private retryPush(kind: string): void {
    if (this.pushRetryTimer >= 0 || this.pushRetryCount >= 3) {
      return;
    }
    this.pushRetryCount = this.pushRetryCount + 1;
    this.pushRetryTimer = setTimeout(() => {
      this.pushRetryTimer = -1;
      this.runPush(kind);
    }, 1500);
  }

  aboutToDisappear(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
    }
    if (this.cloudTimer >= 0) {
      clearInterval(this.cloudTimer);
    }
    if (this.realTimer >= 0) {
      clearInterval(this.realTimer);
    }
    if (this.alertTimer >= 0) {
      clearInterval(this.alertTimer);
    }
    if (this.tailTimer >= 0) {
      clearTimeout(this.tailTimer);
      this.tailTimer = -1;
    }
    if (this.pushRetryTimer >= 0) {
      clearTimeout(this.pushRetryTimer);
      this.pushRetryTimer = -1;
    }
    this.pushRetryCount = 0;
    this.tailKinds = [];
    // 离开页面就断开长连接：不停的话服务端会一直给这个 userId 推，白白占资源
    REALTIME.stop();
    if (this.listener !== null) {
      this.listener.off('change');
    }
    // 页面销毁时一定要停马达，否则退出后还在响
    stopAlarmVibration();
  }

  // 系统返回：接管期间不响应（安全优先），其余按层级回退
  onBackPress(): boolean {
    if (this.takeoverActive()) {
      return true;
    }
    if (this.calling) {
      this.calling = false;
      return true;
    }
    if (this.drawer !== '') {
      this.drawer = '';
      return true;
    }
    if (!this.isMainRoute() || this.forceForbidden) {
      this.back();
      return true;
    }
    if (!this.loggedIn) {
      return false;
    }
    return false;
  }

  /* ============================================================
     主题
     ============================================================ */
  th(): Theme {
    const dark: boolean = this.themeMode === 'auto' ? this.systemDark : this.themeMode === 'dark';
    return themeOf(dark);
  }

  themeName(): string {
    return this.themeMode === 'auto' ? '跟随系统' : (this.themeMode === 'dark' ? '深色' : '浅色');
  }

  /* ============================================================
     服务端真实数据（设备 / 告警 / 简报 / 统计 / 访问记录）
     ============================================================ */

  /** 拉全量。失败保留上一份，不回落假数据。 */
  loadReal(): void {
    if (!CLOUD.enabled || this.realBusy || !this.loggedIn) {
      return;
    }
    this.realBusy = true;
    // 多设备：优先看「当前选中」的那台；没选过就用配置值或账号下第一台
    const preferred: string = this.activeDeviceId !== '' ? this.activeDeviceId : CLOUD.deviceId;
    fetchReal(preferred).then((snap: RealSnapshot) => {
      this.realBusy = false;
      if (!snap.ok) {
        // 拉失败就保留上一份真实数据（可能只是网抖），绝不把列表清空成「没有告警」
        this.realErr = snap.error;
        // token 真的没了（过期 / 服务端判无效）才回登录页；
        // 单纯网络不通时 token 还在，继续留在主页提示"读不到数据"
        if (!isLoggedIn()) {
          this.loggedIn = false;
          this.route = 'login';
        }
        return;
      }
      this.real = snap;
      this.realErr = '';
      // 记下服务端实际选中的设备；角色也只能从服务端派生 ——
      // 谁在这台设备上是什么角色由绑定关系决定，本地不提供「自选身份」
      this.activeDeviceId = snap.deviceId;
      this.applyServerRole(snap.role);
      // 邀请与成员是轻量接口，跟着 60 秒全量一起走，不单独开定时器
      this.loadInvitations();
      if (snap.owner) {
        this.loadMembers(snap.deviceId);
      } else {
        this.members = [];
      }
      // 用合并而不是整表替换：快轮询（3 秒）拉的是最近 8 条，
      // 整表替换会把历史告警和本地合成告警一起抹掉（见 mergeServerAlerts 注释）
      this.mergeServerAlerts(snap.events);
      this.devices = this.devicesFromServer(snap);
      // 传感器档案只有照护角色需要看（网格员/物业的设备页是只读的现场视角）
      if (snap.role === 'GUARDIAN' || snap.role === 'ELDER' || snap.role === '') {
        this.loadSensors(snap.deviceId);
      } else {
        this.sensors = [];
      }
      if (snap.nickname !== '') {
        this.myName = snap.nickname;
      }
      if (snap.phone !== '') {
        this.myPhone = snap.phone;
      }
      if (snap.elderAddress !== '') {
        this.myAddr = snap.elderAddress;
      }
      this.nowMs = Date.now();

      // 今天还没有简报 → 触发一次生成（服务端 POST /briefing/generate 是官方手动入口，按天幂等）。
      // 只试一次，失败不再纠缠。
      // 简报只有照护角色能看/能生成；网格员与物业调它必然 403，不要白发
      const careRole: boolean = snap.role === '' || snap.role === 'GUARDIAN' || snap.role === 'ELDER';
      if (careRole && !this.briefKicked && !this.hasTodayBrief(snap) && snap.deviceId !== '') {
        this.briefKicked = true;
        const did: string = snap.deviceId;
        generateBriefing(did).then(() => {
          this.loadReal();
        }).catch(() => {
          // 活动数据不足时服务端照样返回 insufficient，不会抛错；抛错通常是网络问题，忽略
        });
      }
    }).catch(() => {
      this.realBusy = false;
      this.realErr = '数据加载失败';
    });
  }

  hasTodayBrief(snap: RealSnapshot): boolean {
    for (let i = 0; i < snap.briefs.length; i++) {
      if (snap.briefs[i].offset === 0) {
        return true;
      }
    }
    return false;
  }

  /** 老人姓名：服务端没填就退回设备名，绝不写死「李秀兰」 */
  elderName(): string {
    if (this.real.elderName !== '') {
      return this.real.elderName;
    }
    return this.real.deviceName !== '' ? this.real.deviceName : '老人';
  }

  elderAddr(): string {
    return this.real.elderAddress;
  }

  /** 老人电话：读服务端 device.elder_phone；没登记就明说，绝不写死号码 */
  elderPhone(): string {
    return this.real.elderPhone !== '' ? this.real.elderPhone : '未登记电话';
  }

  /* ---------------- 作息基线（FR-6，只读无开关 §8.8） ----------------
   * 天数全部来自服务端 /baseline 的 warmup{days, elapsedDays}；
   * 以前这里写死「第 3/7 天」+ 7 个圆点里固定点亮 3 个，是纯假数据。
   */

  /** 学习期总天数；服务端没给就按需求居家档 7 天兜底 */
  baselineDays(): number {
    return this.real.baselineDays > 0 ? this.real.baselineDays : 7;
  }

  /** 进度圆点的个数 = 学习期天数 */
  baselineDots(): number[] {
    const arr: number[] = [];
    const days: number = this.baselineDays();
    for (let i = 0; i < days; i++) {
      arr.push(i);
    }
    return arr;
  }

  /** 已点亮几个 = 第几天（elapsedDays 是「过去了几天」，今天算第 1 天） */
  baselineOn(): number {
    return Math.min(this.real.baselineElapsed + 1, this.baselineDays());
  }

  /** 状态条文案：读不到数据就说「读取中」，不编一个天数出来 */
  baselineText(): string {
    const phase: string = this.real.baselinePhase;
    if (phase === 'ADAPTIVE' || phase === 'DRIFT_ALERT') {
      return '已了解您家作息 · 每天都在比对';
    }
    if (phase === '') {
      return '作息基线读取中…';
    }
    return '正在适应您家作息 · 第 ' + this.baselineOn().toString()
      + '/' + this.baselineDays().toString() + ' 天';
  }

  /** 「李秀兰 · 3 号楼 2 单元 501」这种一行文案，住址为空时不留下多余的顿点 */
  elderLine(): string {
    const a: string = this.elderAddr();
    return a === '' ? this.elderName() : this.elderName() + ' · ' + a;
  }

  /* ============================================================
     多设备 / 角色派生 / 成员与邀请
     ============================================================ */

  /** 服务端角色（GUARDIAN / GRID / PROPERTY）→ 界面角色 key */
  mapServerRole(srv: string): string {
    if (srv === 'GRID') {
      return 'grid_member';
    }
    if (srv === 'PROPERTY') {
      return 'property';
    }
    return 'guardian';
  }

  /** 以服务端下发的角色为准；本地不提供「切换身份」的演示入口 */
  applyServerRole(srv: string): void {
    if (srv === '') {
      return;
    }
    const mapped: string = this.mapServerRole(srv);
    if (mapped === this.role) {
      return;
    }
    this.role = mapped;
    // 新角色没有这个页面就退回首页（比如从监护人的「简报」切到网格员）
    const tabs: string[] = roleOf(mapped).tabs;
    if (this.isMainRoute() && tabs.indexOf(this.route) < 0) {
      this.route = 'home';
      this.tab = 'home';
    }
  }

  /** 切换当前查看的设备：网格员 / 物业同时照看多台时靠它换台 */
  switchDevice(id: string): void {
    if (id === '' || id === this.activeDeviceId) {
      return;
    }
    this.activeDeviceId = id;
    // 上一台的告警与整屏状态绝不能带过来 —— 合并、弹窗都以设备为单位
    this.alerts = [];
    this.knownAlertIds = new Set<number>();
    this.announcedClearedIds = new Set<number>();
    this.noticeId = '';
    this.alertBaseline = false;
    this.takeoverId = '';
    this.briefKicked = false;
    stopAlarmVibration();
    this.loadReal();
    this.loadCloud();
    this.loadAlerts();
  }

  /** 当前设备的角色展示文案（设备切换、成员列表共用） */
  memberRoleLabel(role: string): string {
    if (role === 'GUARDIAN') {
      return '监护人';
    }
    if (role === 'GRID') {
      return '社区网格员';
    }
    if (role === 'PROPERTY') {
      return '物业值班';
    }
    return role;
  }

  /** 我收到的待接受邀请（60 秒全量顺带拉，不单独开轮询） */
  loadInvitations(): void {
    if (!this.loggedIn) {
      return;
    }
    listInvitations().then((items: InvitationVo[]) => {
      this.invitations = items;
    }).catch(() => {
      // 拿不到就保持上一份，绝不显示成「没有邀请」
    });
  }

  /** 开发板下挂的传感器清单 */
  loadSensors(deviceId: string): void {
    if (!this.loggedIn || deviceId === '') {
      return;
    }
    listSensors(deviceId).then((items: SensorVo[]) => {
      this.sensors = items;
    }).catch(() => {
      // 拿不到就保留上一份：不能因为一次网络抖动就说「这台板子没有传感器」
    });
  }

  /** 设备成员列表（仅 owner 可调，服务端兜底拦截） */
  loadMembers(deviceId: string): void {
    if (!this.loggedIn || deviceId === '') {
      return;
    }
    listMembers(deviceId).then((items: BindingMemberVo[]) => {
      this.members = items;
    }).catch(() => {
      this.members = [];
    });
  }

  /** 发出邀请：先挂起（PENDING_ACCEPT），对方接受后才生效 */
  submitInvite(): void {
    if (this.inviteBusy || this.activeDeviceId === '') {
      return;
    }
    const phone: string = this.invitePhone.trim();
    if (!/^1\d{10}$/.test(phone)) {
      this.memberMsg = '请输入对方的 11 位手机号';
      return;
    }
    this.inviteBusy = true;
    this.memberMsg = '';
    inviteMember(this.activeDeviceId, phone, this.inviteRole).then(() => {
      this.inviteBusy = false;
      this.inviteOpen = false;
      this.invitePhone = '';
      this.memberMsg = '已发出邀请，对方接受后生效';
      this.loadMembers(this.activeDeviceId);
    }).catch((e: Object) => {
      this.inviteBusy = false;
      const err: Error = e as Error;
      this.memberMsg = err.message === undefined || err.message === '' ? '邀请失败，请稍后重试' : err.message;
    });
  }

  /** 移除成员或撤销邀请（服务端拦截「移除自己」） */
  removeMember(bindingId: number): void {
    if (this.activeDeviceId === '') {
      return;
    }
    unbindMember(this.activeDeviceId, bindingId).then(() => {
      this.memberMsg = '已移除';
      this.loadMembers(this.activeDeviceId);
    }).catch((e: Object) => {
      const err: Error = e as Error;
      this.memberMsg = err.message === undefined || err.message === '' ? '移除失败，请稍后重试' : err.message;
    });
  }

  /** 接受邀请：绑定生效后，这台设备会出现在我的列表里 */
  acceptInvite(bindingId: number): void {
    acceptInvitation(bindingId).then(() => {
      this.loadInvitations();
      this.loadReal();
    }).catch((e: Object) => {
      const err: Error = e as Error;
      this.getUIContext().getPromptAction().showToast({
        message: err.message === undefined || err.message === '' ? '接受失败，请稍后重试' : err.message,
        duration: 2200
      });
    });
  }

  declineInvite(bindingId: number): void {
    declineInvitation(bindingId).then(() => {
      this.loadInvitations();
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '操作失败，请稍后重试', duration: 2200 });
    });
  }

  /** 服务端 alert_type（7 类）→ 界面 8 类（TYPE_KEYS） */
  mapAlertType(t: string): string {
    if (t === 'GAS_SMOKE') {
      return 'SMOKE';
    }
    if (t === 'ENV_ABNORMAL') {
      return 'TEMP';
    }
    if (t === 'NO_ACTIVITY' || t === 'BASELINE_DRIFT') {
      return 'INACTIVITY';
    }
    if (t === 'DEVICE_OFFLINE') {
      return 'OFFLINE';
    }
    if (t === 'SOS') {
      return 'SOS';
    }
    return 'FALL';
  }

  /** 服务端 state → 界面三态；PENDING 也算「待处置」 */
  mapAlertState(s: string): string {
    if (s === 'ACKED') {
      return 'ACKED';
    }
    if (s === 'CLEARED') {
      return 'CLEARED';
    }
    return 'ALERTING';
  }

  /** 服务端 CLEAR 结果（5 类）→ 界面处置码 */
  mapClearResult(r: string): string {
    if (r === 'FALSE_ALARM') {
      return 'false';
    }
    if (r === 'HANDLED_ON_SITE') {
      return 'visit';
    }
    if (r === 'HANDLED_REMOTE') {
      return 'call';
    }
    return 'other';
  }

  /** 界面处置码 → 服务端 CLEAR 结果（只接受 5 个枚举值） */
  serverResult(code: string): string {
    if (code === 'false') {
      return 'FALSE_ALARM';
    }
    if (code === 'visit' || code === 'visit_ok' || code === 'visit_family' || code === 'onsite') {
      return 'HANDLED_ON_SITE';
    }
    if (code === 'call' || code === 'notify') {
      return 'HANDLED_REMOTE';
    }
    return 'OTHER';
  }

  /** 服务端一条告警 → 界面模型（纯映射，不含任何合并策略） */
  toAlertItem(e: AlertVo): AlertItem {
    const raw: number = e.triggeredAt === undefined ? Number.NaN : Date.parse(e.triggeredAt);
    const a: AlertItem = new AlertItem(
      this.mapAlertType(e.type === undefined ? '' : e.type),
      this.mapAlertState(e.state === undefined ? '' : e.state),
      Number.isNaN(raw) ? Date.now() : raw);
    a.serverId = e.id === undefined ? 0 : e.id;
    if (a.serverId > 0) {
      a.id = 'e' + a.serverId.toString();
    }
    const ack: number = e.ackedAt === undefined ? Number.NaN : Date.parse(e.ackedAt);
    a.ackedAt = Number.isNaN(ack) ? 0 : ack;
    const clr: number = e.closedAt === undefined ? Number.NaN : Date.parse(e.closedAt);
    a.clearedAt = Number.isNaN(clr) ? 0 : clr;
    // 设备端解除（老人按 K3 取消 / 读数回落）：只打标，不改 state —— 事件仍在待处置
    const dev: number = e.deviceClearedAt === undefined ? Number.NaN : Date.parse(e.deviceClearedAt);
    a.deviceClearedAt = Number.isNaN(dev) ? 0 : dev;
    // 固件上报的「哪一项超了」：gas / temp / humi。空串 = 老固件没报
    a.cause = e.cause === undefined ? '' : e.cause;
    if (a.state === 'CLEARED') {
      const r: string = e.clearResult === undefined ? '' : e.clearResult;
      if (r === '') {
        // 没有人工处置记录 = 固件上报 alarmState=OFF 自动闭环的（服务端 closeByType）
        a.disposal = new Disposal('auto', '设备端已解除', '', '', '系统');
      } else {
        const code: string = this.mapClearResult(r);
        a.disposal = new Disposal(code, this.labelOf(code), '', '', '');
      }
    }
    return a;
  }

  indexOfServerAlert(list: AlertItem[], serverId: number): number {
    for (let i = 0; i < list.length; i++) {
      if (list[i].serverId === serverId) {
        return i;
      }
    }
    return -1;
  }

  /**
   * 界面类型的「等价键」。
   * K3 报警输入与 SOS 是同一件事 —— 固件按 K3 上报的就是 `alarmType=sos`
   * （见 iot.c 的 manual alarm 分支）。不归一的话，
   * 本地从 k3Status 合成的那条（type='K3'）和服务端那条（type='SOS'）会并列出现。
   */
  alertTypeKey(type: string): string {
    return type === 'K3' ? 'SOS' : type;
  }

  /**
   * 找一条「本地从 shadow 临时合成」的同类型未闭环告警（serverId = 0）。
   * 服务端权威告警到达后要用它替换掉，否则同一次超限会并列两条：
   * 一条叫「云端监测到可燃气体…」（本地）、一条叫「烟雾 / 可燃气体异常」（服务端）。
   */
  indexOfLocalAlert(list: AlertItem[], type: string): number {
    const key: string = this.alertTypeKey(type);
    for (let i = 0; i < list.length; i++) {
      const a: AlertItem = list[i];
      if (a.serverId === 0 && this.alertTypeKey(a.type) === key && a.state !== 'CLEARED') {
        return i;
      }
    }
    return -1;
  }

  /**
   * 把服务端告警合并进 this.alerts，并对「刚出现且仍待处置」的告警拉起整屏。
   *
   * ⚠️ 不能整表替换（`this.alerts = alertsFromServer(snap)`）：
   *   ① 快轮询只拉最近 8 条，整表替换会把历史告警全删掉，预警页「已处置」直接清空；
   *   ② inject() 出来的本地演示告警（serverId=0）也会被一起抹掉。
   *   所以按 serverId 做 upsert。
   *
   * ⚠️ 首帧不是「一律不弹」：最近 5 分钟内触发且仍未处置的 level 3 告警要弹一次
   *   （App 被系统杀掉后重开、老人先按了 K3 才拿起手机，这两种情况都得看到红屏）；
   *   但库里躺着的几小时前历史告警不弹，否则一进 App 就糊一脸。
   */
  /**
   * 同步发一条系统通知。
   *
   * 为什么必须有：App 在后台或被锁屏时，页面上的红屏根本没人看得到，
   * 3 秒轮询也照样跑（只要进程还在）。系统通知是这种情况下唯一的提示手段。
   * 前台由 notifyAlert 内部过滤掉，避免和红屏重复。
   */
  announceAlarm(a: AlertItem, cleared: boolean): void {
    const dev: string = this.real.deviceName === '' ? '监测设备' : this.real.deviceName;
    const title: string = cleared ? '安居鹤 · 现场已解除，待确认' : ('安居鹤 · ' + this.alertTitle(a));
    const text: string = cleared
      ? (fmtClock(a.deviceClearedAt) + ' 解除 · ' + typeOf(a.type).name + '，还没有人确认')
      : (dev + ' · ' + typeOf(a.type).name + '，请立即确认');
    notifyAlert(title, text, a.serverId > 0 ? a.serverId : 1001);
  }

  mergeServerAlerts(list: AlertVo[]): void {
    const next: AlertItem[] = this.alerts.slice();

    for (let i = 0; i < list.length; i++) {
      const m: AlertItem = this.toAlertItem(list[i]);
      if (m.serverId <= 0) {
        continue;
      }
      const at: number = this.indexOfServerAlert(next, m.serverId);
      this.knownAlertIds.add(m.serverId);

      /*
       * ⚠️ 「现场已解除」不等于「不用提示」。
       * 老人按一下 K3 就松手（ON→OFF 只隔几秒），服务端立刻写上 device_cleared_at，
       * 而 3 秒轮询拉到时 shouldTakeover 必然是 false —— 于是家属/网格员毫无感知。
       * 这里补一条轻提示：顶部条 + 一次短震，10 分钟内的、每台只提示一次。
       */
      // 求助 / 跌倒由 shouldTakeover 走红屏；现场力量同理（整屏就是出勤单）。
      // 这里只管「照护角色 + 环境类」：读数回落即降级成轻提示。
      const humanTriggered: boolean = m.type === 'SOS' || m.type === 'K3' || m.type === 'FALL';
      const fieldRole: boolean = this.role === 'grid_member' || this.role === 'property';
      if (!humanTriggered && !fieldRole && m.serverId > 0 && m.level >= 3 && m.state !== 'CLEARED'
        && m.deviceClearedAt > 0
        && !this.announcedClearedIds.has(m.serverId)
        && Date.now() - m.ts <= 10 * MIN) {
        this.announcedClearedIds.add(m.serverId);
        if (this.noticeId === '' && !this.takeoverLocked()) {
          this.noticeId = m.id;
          pulseOnce();
          this.announceAlarm(m, true);
        }
      }

      if (at >= 0) {
        // 已存在：只同步状态，不覆盖本地已经填好的处置文案
        const old: AlertItem = next[at];
        // 现场「解除 → 又报警」（老人取消之后又按了一次 K3）：
        // 这种情况必须重新拉起整屏，否则第二次求助就被当成"已看过的老消息"了
        const reopened: boolean = old.deviceClearedAt > 0 && m.deviceClearedAt === 0;
        old.state = m.state;
        old.ackedAt = m.ackedAt;
        old.clearedAt = m.clearedAt;
        old.deviceClearedAt = m.deviceClearedAt;
        old.cause = m.cause;
        if (m.disposal !== null) {
          old.disposal = m.disposal;
        }
        if (reopened && m.state === 'ALERTING'
          && !this.takeoverLocked() && this.shouldTakeover(old)) {
          this.takeoverId = old.id;
          startAlarmVibration(CLOUD.vibrateMs, CLOUD.vibrateGapMs);
          this.announceAlarm(old, false);
        }
      } else {
        // 服务端权威告警到了：先摘掉本地从 shadow 合成的同类型临时告警，
        // 避免「可燃气超限」同时出现两条说法不一样的告警
        const dupIdx: number = this.indexOfLocalAlert(next, m.type);
        if (dupIdx >= 0) {
          const dup: AlertItem = next[dupIdx];
          if (this.takeoverId === dup.id) {
            // 正弹着的就是那条临时的，把整屏切到服务端这条，别让红屏突然消失
            this.takeoverId = m.id;
          }
          next.splice(dupIdx, 1);
        }
        next.push(m);
      }
    }

    next.sort((x: AlertItem, y: AlertItem) => y.ts - x.ts);
    this.alerts = next;
    this.alertBaseline = true;

    /*
     * 选一条该拉整屏的。
     *
     * ⚠️ 不能再用「本次批次里第一条新告警」那条规则，它有两个硬伤：
     *   ① 同一批里既有可燃气又有跌倒（同一家人很可能同时触发），只会弹第一条；
     *   ② 正在弹 A 的时候来了 B，B 被记成「已见过」，等 A 关掉 B 再也不会弹。
     * 所以改成「只要当前没有整屏，就在最近 5 分钟、可见、该弹的告警里挑最高优先级的」。
     * 已确认（ACKED）/ 已闭环 / 本次会话里点过「知道了」的，都会被 shouldTakeover 挡掉。
     */
    if (this.takeoverLocked()) {
      return;
    }
    const nowMs: number = Date.now();
    const candidates: AlertItem[] = next.filter((x: AlertItem) =>
      this.visible(x) && this.shouldTakeover(x) && nowMs - x.ts <= 300000);
    const top: AlertItem | null = this.pickPrimary(candidates);
    if (top !== null) {
      this.takeoverId = top.id;
      startAlarmVibration(CLOUD.vibrateMs, CLOUD.vibrateGapMs);
      this.announceAlarm(top, false);
    }
  }

  /**
   * 告警快轮询（3 秒，只打 /events 一个接口）。
   * 全量 60 秒一次只够刷简报与统计，撑不住「按下即有」的告警体验。
   */
  loadAlerts(): void {
    if (!CLOUD.enabled || this.alertBusy || !this.loggedIn || this.real.deviceId === '') {
      return;
    }
    this.alertBusy = true;
    fetchAlerts(this.real.deviceId, 8).then((list: AlertVo[]) => {
      this.alertBusy = false;
      this.mergeServerAlerts(list);
    }).catch(() => {
      this.alertBusy = false;
    });
  }

  devicesFromServer(snap: RealSnapshot): DeviceItem[] {
    const list: DeviceItem[] = [];
    for (let i = 0; i < snap.devices.length; i++) {
      const d: DeviceVo = snap.devices[i];
      const name: string = d.displayName === undefined || d.displayName === '' ? '监测终端' : d.displayName;
      const room: string = d.installLocation === undefined ? '' : d.installLocation;
      // online 由服务端判定：device_shadow.online=1 且 90 秒内有过上报。
      // 以前直接读影子上的粘性标记，设备断电十小时还显示"在线"。
      const online: boolean = d.online === true;
      // 离线时把「最后上报」写出来，别只说"离线"——家属要的是"多久没动静了"
      let note: string = online ? '有数据' : '离线';
      if (!online) {
        const lastSeen: string = d.lastSeenAt === undefined ? '' : d.lastSeenAt;
        const seen: number = lastSeen === '' ? Number.NaN : Date.parse(lastSeen);
        note = Number.isNaN(seen) ? '从未上报' : ('最后上报 ' + fmtRel(seen));
      }
      list.push(new DeviceItem(d.deviceId === undefined ? '' : d.deviceId, name, room, '',
        note, online ? 'on' : 'off', true));
    }
    return list;
  }

  /**
   * 「当前这台」真实设备是否离线。
   * 判据在服务端（90 秒无上报即离线），前端只做汇总，不自己再算超时 ——
   * 两端各算一套必然对不上。多设备时 A 离线不能误判成 B 也离线。
   */
  realDeviceOffline(): boolean {
    const list: DeviceVo[] = this.real.devices;
    if (list.length === 0) {
      return false;   // 还没拉到数据，不能断言"离线"
    }
    for (let i = 0; i < list.length; i++) {
      if (list[i].deviceId === this.real.deviceId) {
        return list[i].online !== true;
      }
    }
    // 当前设备已不在我的列表里（刚被解绑）：按离线处理，宁可提示也别装没事
    return true;
  }

  /**
   * 界面统一的「设备离线」判定 = 演示开关 || 真实设备全离线。
   *
   * ⚠️ 以前界面各处直接读 `this.gatewayOffline`，而它只有演示菜单会置 true，
   * 真实设备掉线时永远是 false —— 这就是"板子都拔电了，App 还显示在线"的原因。
   */
  deviceOffline(): boolean {
    return this.gatewayOffline || this.realDeviceOffline();
  }

  /** 当前设备最后一次上报的时刻（毫秒）；没有记录返回 0 */
  lastSeenMs(): number {
    const list: DeviceVo[] = this.real.devices;
    let best: number = 0;
    for (let i = 0; i < list.length; i++) {
      if (list[i].deviceId !== this.real.deviceId) {
        continue;
      }
      const raw: string = list[i].lastSeenAt || '';
      const t: number = raw === '' ? Number.NaN : Date.parse(raw);
      if (!Number.isNaN(t) && t > best) {
        best = t;
      }
    }
    return best;
  }

  /** 「最后上报 今天 09:52」/「从未上报」—— 离线时要说清楚多久没动静了 */
  lastSeenText(): string {
    const t: number = this.lastSeenMs();
    return t > 0 ? ('最后上报 ' + fmtRel(t)) : '从未上报';
  }

  /* ============================================================
     安居鹤服务端：读实时影子（含家庭状态与活跃告警）
     ============================================================ */
  loadCloud(): void {
    if (!CLOUD.enabled || this.cloudBusy || !this.loggedIn) {
      return;
    }
    this.cloudBusy = true;
    fetchSnapshot(this.activeDeviceId !== '' ? this.activeDeviceId : CLOUD.deviceId).then((snap: CloudSnapshot) => {
      this.cloudBusy = false;
      if (snap.ok) {
        this.cloud = snap;
        this.cloudError = '';
        this.cloudStale = false;
        this.syncCloudAlerts();
      } else {
        // 偶发失败（握手超时、临时 5xx）不把已有数据清成演示值，
        // 否则每失败一次界面就闪一下，看着像「刷新很慢还乱跳」
        this.cloudError = snap.error;
        this.cloudStale = this.cloud.ok;
        if (!this.cloud.ok) {
          this.cloud = snap;
        }
      }
      this.nowMs = Date.now();
    }).catch(() => {
      this.cloudBusy = false;
      this.cloudError = '请求异常';
    });
  }

  /**
   * 云端状态落到告警列表：燃气超阈值 / 检测到跌倒时补一条真实告警，
   * 这样看板红卡、Hero 结论、预警列表、详情页说的是同一件事。
   * 条件消失时只撤掉仍在「待处置」的云端告警，动过的记录保留。
   */
  syncCloudAlerts(): void {
    if (!this.cloud.ok) {
      return;
    }
    this.ensureCloudAlert('cloud-gas', 'SMOKE', this.cloud.gasAlarm,
      '云端监测到可燃气体 ' + this.cloud.gas + ' ' + CLOUD.gasUnit + '，高于阈值 ' +
        CLOUD.gasAlarmLevel.toString() + ' ' + CLOUD.gasUnit);
    this.ensureCloudAlert('cloud-fall', 'FALL', this.cloud.fall, '设备端检测到跌倒特征');
    // K3 报警输入：ON 即最高级别，直接弹整屏接管 + 震动手机
    this.ensureCloudAlert('cloud-k3', 'K3', this.cloud.k3Alarm,
      '云端 k3Status = ' + this.cloud.k3 + '（设备报警输入）');
  }

  /**
   * 云端条件落成一条告警：一律直接进「待处置」，
   * 要不要整屏接管由 shouldTakeover() 按类型和角色判定，这里不预先降级。
   * 条件消失只撤掉还没被处理过的告警，动过的记录留着。
   */
  /** 服务端是否已有同类未闭环告警（有的话本地不再合成一条，否则同一次燃气超限会出现两条） */
  hasServerOpen(type: string): boolean {
    const key: string = this.alertTypeKey(type);
    for (let i = 0; i < this.alerts.length; i++) {
      const a: AlertItem = this.alerts[i];
      if (a.serverId > 0 && this.alertTypeKey(a.type) === key && a.state !== 'CLEARED') {
        return true;
      }
    }
    return false;
  }

  ensureCloudAlert(id: string, type: string, on: boolean, why: string): void {
    let idx: number = -1;
    for (let i = 0; i < this.alerts.length; i++) {
      if (this.alerts[i].id === id) {
        idx = i;
        break;
      }
    }
    if (on && idx < 0) {
      if (this.hasServerOpen(type)) {
        return;
      }
      const a: AlertItem = new AlertItem(type, 'ALERTING', Date.now());
      a.id = id;
      a.why = why;
      if (this.takeoverLocked()) {
        a.arrivedDuringTakeover = true;
      }
      const next: AlertItem[] = [a];
      this.alerts = next.concat(this.alerts);
      // 云端报警自己也能拉起整屏：不能只靠手势注入那条路径
      if (!this.takeoverLocked() && this.shouldTakeover(a)) {
        this.takeoverId = a.id;
        startAlarmVibration(CLOUD.vibrateMs, CLOUD.vibrateGapMs);
      }
    } else if (!on && idx >= 0) {
      const hit: AlertItem = this.alerts[idx];
      if (hit.state === 'ALERTING') {
        // 现场条件消失：只标记「已解除」，**不再整条删掉**。
        // 删掉 = 从列表里凭空消失，等于让 App 自己闭环了；而老人按 K3 取消只是
        // 「现场不再危险」，家属还没确认过。这条是本地临时记录（serverId=0），
        // 服务端权威告警到达时会被 indexOfLocalAlert 替换掉，不用担心长期挂着。
        hit.deviceClearedAt = Date.now();
        if (this.takeoverId === id) {
          this.takeoverId = '';
          stopAlarmVibration();
        }
        this.touch();
      }
    }
  }

  cloudSourceText(): string {
    return this.cloud.ok ? '安居鹤服务端' : '本地演示数据';
  }

  /** 云端数据自己的时间（设备上报时刻），比「刷新时刻」更能说明数据新旧 */
  dataClock(): string {
    const ms: number = this.cloud.ok && this.cloud.updatedAt > 0
      ? this.cloud.updatedAt : Date.now();
    const d: Date = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n.toString() : n.toString();
    return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
  }

  /**
   * 顶栏「更新于 HH:mm」。
   * ⚠️ 不能写 `fmtClock(Date.now())`：build 不会因为时间流逝而重建，
   * 那样会一直停在进页面那一刻（实测停在 22:04 十分钟不动）。
   * 这里取设备上报时刻（cloud.updatedAt），它随每次轮询变成新值，界面自然刷新。
   */
  headerClock(): string {
    const ms: number = this.cloud.ok && this.cloud.updatedAt > 0 ? this.cloud.updatedAt : this.nowMs;
    const d: Date = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n.toString() : n.toString();
    return p(d.getHours()) + ':' + p(d.getMinutes());
  }

  cloudStateText(): string {
    if (!CLOUD.enabled) {
      return '未启用 · 填好 CloudConfig 后重新运行';
    }
    if (this.cloudBusy) {
      return '同步中…';
    }
    if (this.cloud.ok) {
      return this.cloudStale ? '数据可能延迟 · ' + this.cloudError : '已同步';
    }
    return this.cloud.error === '' ? '尚未同步' : this.cloud.error;
  }

  needTick(): boolean {
    if (this.takeoverId !== '') {
      return true;
    }
    return this.alerts.some((a: AlertItem) => a.state === 'ACKED');
  }

  /* ============================================================
     数据种子
     ============================================================ */
  /**
   * ⚠️ 这两个函数原来返回 4 条写死的告警 + 4 台写死的设备（原型数据）。
   * 现在只做「服务端快照 → 界面模型」的映射：服务端没有就是空，不伪造。
   * 保留函数名是为了不动调用点（aboutToAppear 的复位逻辑还在用）。
   */
  seedAlerts(): AlertItem[] {
    const list: AlertItem[] = [];
    for (let i = 0; i < this.real.events.length; i++) {
      list.push(this.toAlertItem(this.real.events[i]));
    }
    list.sort((x: AlertItem, y: AlertItem) => y.ts - x.ts);
    return list;
  }

  seedDevices(): DeviceItem[] {
    return this.devicesFromServer(this.real);
  }

  /* ============================================================
     推导：家的状态（唯一真源）
     ============================================================ */
  openAlerts(): AlertItem[] {
    return this.alerts.filter((a: AlertItem) => a.state !== 'CLEARED');
  }

  /**
   * 今天已记录的活动次数。
   * 取服务端统计里今天那一行；没有就退回今天简报的指标；
   * 都没有返回 -1（**不是 0**）—— 0 会被说成「今天没有任何活动」，那是另一种结论。
   */
  todayActivityCount(): number {
    const today: string = isoDate(Date.now());
    for (let i = 0; i < this.real.stats.length; i++) {
      if (this.real.stats[i].statDate === today) {
        const n: number | undefined = this.real.stats[i].activityCount;
        return n === undefined ? -1 : n;
      }
    }
    for (let i = 0; i < this.real.briefs.length; i++) {
      if (this.real.briefs[i].offset === 0) {
        return this.real.briefs[i].activityCount;
      }
    }
    return -1;
  }

  /**
   * 账号下还没有任何可用设备（不是网络故障）。
   *
   * 为什么必须单独一个页面：网格员 / 物业注册完本来就没有设备 —— 设备是**家属邀请**才有的。
   * 以前这种情况会掉进「监护人的空看板」：角色显示错、指标全空、看起来全是 bug，
   * 其实只是「还没被邀请」。这里把话说清楚，并直接给出下一步动作。
   */
  noDevice(): boolean {
    if (!this.loggedIn || this.real.ok) {
      return false;
    }
    if (this.real.deviceId !== '') {
      return false;
    }
    return this.realErr.indexOf('没有绑定设备') >= 0;
  }

  /** 未被邀请时的身份说明：用的是注册时自选的身份，仅文案 */
  wantedRoleName(): string {
    if (this.wantedRole === 'grid_member') {
      return '社区网格员';
    }
    if (this.wantedRole === 'property') {
      return '物业值班';
    }
    return '家属';
  }

  @Builder NoDeviceView() {
    Row().height(10)
    Column() {
      Row() {
        AppIcon({ name: 'device', iconSize: 24, color: this.th().off, sw: 1.7 })
      }
      .width(48)
      .height(48)
      .borderRadius(14)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.th().sunken)

      Text('还没有连上任何设备')
        .fontSize(19)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .margin({ top: 14 })
      Text((this.wantedRole === 'guardian' || this.wantedRole === ''
        ? '这个账号还没有绑定设备。'
        : ('您以「' + this.wantedRoleName() + '」身份注册，但还没有任何设备邀请您加入。'))
        + (this.wantedRole === 'guardian' || this.wantedRole === ''
          ? '添加设备后，看板才会有数据。'
          : '设备由家属（owner）在 App 里邀请，接受后才会出现在这里。'))
        .fontSize(14)
        .lineHeight(23)
        .fontColor(this.th().text2)
        .margin({ top: 8 })
        .width('100%')
    }
    .width('100%')
    .padding(20)
    .margin({ top: 4 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .alignItems(HorizontalAlign.Start)

    // 已经有邀请的话，这里能直接接受 —— 否则网格员永远等不到下一步
    this.InvitationsCard()

    if (this.wantedRole === 'guardian' || this.wantedRole === '') {
      Text('添加设备')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().onBrand)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .backgroundColor(this.th().brandFill)
        .margin({ top: 14 })
        .onClick(() => {
          this.go('device');
        })
    }

    Text(this.realBusy ? '正在检查…' : '重新检查')
      .fontSize(15)
      .fontColor(this.th().text2)
      .height(46)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .border({ width: 1, color: this.th().lineStrong })
      .margin({ top: 10 })
      .onClick(() => {
        this.loadInvitations();
        this.loadReal();
        this.loadCloud();
      })

    this.Hint(this.realErr === '' ? '连上设备后，这里会显示这台设备的告警、简报与处置记录。' : this.realErr)
  }

  deriveHomeSafety(): string {
    const open: AlertItem[] = this.openAlerts();
    // 只有「现场仍在持续」的 3 级告警才算高度警惕。
    // 现场已解除但还没人处置的，降到 watch —— 事得确认，但家里现在不危险了。
    if (open.some((a: AlertItem) => a.level === 3 && a.state === 'ALERTING' && a.deviceClearedAt === 0)) {
      return 'critical';
    }
    const staleAcked: boolean = open.some((a: AlertItem) =>
      a.level === 3 && a.state === 'ACKED' && (Date.now() - a.ackedAt) > 30 * MIN);
    if (this.deviceOffline()) {
      return 'restricted';
    }
    const fresh12: boolean = open.some((a: AlertItem) =>
      a.level <= 2 && a.state === 'ALERTING');
    // 现场已解除的 3 级告警也算"有待确认的事"，进 watch 档
    const clearedL3: boolean = open.some((a: AlertItem) =>
      a.level === 3 && a.deviceClearedAt > 0);
    if (fresh12 || staleAcked || clearedL3) {
      return 'watch';
    }
    return 'normal';
  }

  findAlert(id: string): AlertItem | null {
    for (let i = 0; i < this.alerts.length; i++) {
      if (this.alerts[i].id === id) {
        return this.alerts[i];
      }
    }
    return null;
  }

  isDismissedInSession(a: AlertItem): boolean {
    const d: DismissRec | undefined = this.dismiss.get(a.id);
    if (d === undefined) {
      return false;
    }
    return d.atState === a.state && d.atLevel === a.level;
  }

  /**
   * 这条告警要不要整屏接管 —— 全 App **唯一**的判定入口。
   *
   * 条件（全部满足才弹）：
   *   1. level >= 3；
   *   2. state === 'ALERTING'（ACKED / CLEARED 都不弹）；
   *   3. 本次会话里没点过「知道了」（isDismissedInSession）。
   * 另有一个降级条件：环境类告警如果已标记现场解除，就不弹（走顶部提示条）。
   *
   * 为什么要区分"人触发的"和"读数触发的"：
   * SOS / FALL 是人按的、人摔的，现场取消只说明"现在没事"，不代表"不用来人"，
   * 所以即便 deviceClearedAt 有值也要弹；环境类读数回落就能认定脱离危险，不必再吓人。
   * 网格员/物业例外 —— 他们的整屏是出勤单，不是弹窗，解除也要看。
   *
   * 用 >= 而不是 ===：以后加 level 4 不用改这里。
   */
  shouldTakeover(a: AlertItem | null): boolean {
    if (a === null) {
      return false;
    }
    /*
     * 「现场已解除」要不要拦红屏，得分告警是谁触发的：
     *   · 求助 / 跌倒 = **人按的、人摔的**。哪怕老人按完又取消，家属和网格员也必须看到 ——
     *     取消代表"现场没事了"，不代表"不用来人"。这正是「按了 K3 却不弹」的直接原因。
     *   · 环境类（可燃气 / 温湿度）= 读数回落即可判定脱离危险，不必再拉红屏吓人，
     *     改走顶部轻提示条（见 mergeServerAlerts）。
     */
    const humanTriggered: boolean = a.type === 'SOS' || a.type === 'K3' || a.type === 'FALL';
    /*
     * 网格员 / 物业是「现场力量」：他们收到的整屏不是"吓人弹窗"，而是**出勤单**。
     * 现场解除（读数回落 / 老人取消）只说明危险可能在减退，人还是得到场看一眼，
     * 所以对他们不做"解除就不弹"的降级 —— 否则物业永远等不到消防燃气通知。
     */
    const fieldRole: boolean = this.role === 'grid_member' || this.role === 'property';
    if (a.deviceClearedAt > 0 && !humanTriggered && !fieldRole) {
      return false;
    }
    // 用 >= 而不是 ===：以后再加 level 4 的「紧急」也不用改这里
    return a.level >= 3 && a.state === 'ALERTING' && !this.isDismissedInSession(a);
  }

  /**
   * 当前正在整屏的那条告警；锁指向的告警已失效时返回 null。
   *
   * 注意它同时承担"校验"职责：takeoverId 指向的告警可能已经 ACKED / 被删 / 现场解除，
   * 这时界面应该自己撤下红屏，而不是继续显示一条过期内容。
   */
  takeoverAlert(): AlertItem | null {
    if (this.takeoverId === '') {
      return null;
    }
    const a: AlertItem | null = this.findAlert(this.takeoverId);
    if (a === null || !this.shouldTakeover(a)) {
      return null;
    }
    return a;
  }

  takeoverActive(): boolean {
    return this.takeoverAlert() !== null;
  }

  /**
   * 整屏是否「真的还在弹」；顺手释放僵尸锁。
   *
   * <p>⚠️ 这是「App 再也不弹全屏」的唯一根因入口，别改回裸的 `takeoverId !== ''`：
   * {@code takeoverId} 只是一把「现在正弹着 A」的锁，可它的目标会因为**别处**的原因失效 ——
   * 告警被服务端删掉、读数回落被标现场解除（环境类会被 shouldTakeover 挡掉）、
   * 本次会话点过「知道了」。这时 {@link takeoverAlert} 返回 null（界面看起来正常、红屏自己消失），
   * 但锁还在，于是后面每一条新告警都在 `takeoverId !== ''` 那一关被挡住，
   * 表现为<b>报警照收到、红屏再也不弹</b>，重启 App 才恢复。
   *
   * <p>所以任何「要不要让新告警接管」的判断都必须走这里，而不是直接读 takeoverId。
   */
  private takeoverLocked(): boolean {
    if (this.takeoverId === '') {
      return false;
    }
    const cur: AlertItem | null = this.findAlert(this.takeoverId);
    if (cur !== null && this.shouldTakeover(cur)) {
      return true;
    }
    this.takeoverId = '';
    stopAlarmVibration();
    return false;
  }

  rankOf(a: AlertItem): number {
    if (a.type === 'SOS') {
      return 1;
    }
    if (a.type === 'FALL') {
      return 2;
    }
    if (a.type === 'SMOKE') {
      return 3;
    }
    if (a.type === 'INACTIVITY') {
      return 4;
    }
    return 5;
  }

  pickPrimary(list: AlertItem[]): AlertItem | null {
    const alerting: AlertItem[] = list.filter((a: AlertItem) => a.state === 'ALERTING');
    if (alerting.length === 0) {
      return null;
    }
    alerting.sort((x: AlertItem, y: AlertItem) => {
      const r: number = this.rankOf(x) - this.rankOf(y);
      return r !== 0 ? r : x.ts - y.ts;
    });
    return alerting[0];
  }

  stateRank(a: AlertItem): number {
    if (a.state === 'ALERTING') {
      return 0;
    }
    if (a.state === 'ACKED') {
      return 1;
    }
    return 2;
  }

  sortAlerts(list: AlertItem[]): AlertItem[] {
    const out: AlertItem[] = list.slice();
    out.sort((x: AlertItem, y: AlertItem) => {
      const l: number = y.level - x.level;
      if (l !== 0) {
        return l;
      }
      const s: number = this.stateRank(x) - this.stateRank(y);
      if (s !== 0) {
        return s;
      }
      return y.ts - x.ts;
    });
    return out;
  }

  /** 同一个判断要管住三件事：列表里有没有、接不接管、演示台能不能注入 */
  /**
   * 角色可见的告警类型 —— 与服务端 {@code AccessService.visibleAlertTypes} 保持同一口径。
   *
   * 服务端已经按角色裁剪过列表，这里再挡一次是为了本地合成告警（serverId=0，
   * 例如影子里的 k3Status）不会漏给物业。两边规则不一致时会互相打架，所以只写这一份：
   *   · 监护人：全部
   *   · 网格员：跌倒 / 求助 / 烟雾燃气（需要上门的）
   *   · 物业值班：只有烟雾燃气（消防类）
   */
  typeVisible(t: string): boolean {
    if (this.role === 'guardian') {
      return true;
    }
    const key: string = this.alertTypeKey(t);
    if (this.role === 'grid_member') {
      return key === 'FALL' || key === 'SOS' || key === 'SMOKE';
    }
    return key === 'SMOKE';
  }

  visible(a: AlertItem): boolean {
    return this.typeVisible(a.type);
  }

  /**
   * 列表项的重建键（ForEach 第三参）。
   *
   * ⚠️ 不能只用 `a.id`：`AlertItem` 是普通 class（不是 @Observed），
   * ForEach 见到相同 key 就不会重建这一项 —— 而 mergeServerAlerts 改的是
   * **同一个对象的属性**（state / ackedAt / deviceClearedAt），
   * 于是「已确认」「现场已解除」这类变化界面上永远看不到，必须退出再进来才更新。
   * 把状态与解除时刻拼进 key，一变就重建该项。
   */
  alertRenderKey(a: AlertItem): string {
    return a.id + '|' + a.state + '|' + a.deviceClearedAt.toString();
  }

  openCount(): number {
    return this.openAlerts().filter((a: AlertItem) => this.visible(a)).length;
  }

  ackedAlert(): AlertItem | null {
    const list: AlertItem[] = this.alerts.filter((a: AlertItem) => a.state === 'ACKED');
    return list.length > 0 ? list[0] : null;
  }

  /* ============================================================
     Hero 文案（4 档 = 家的状态）
     ============================================================ */
  heroData(): HeroData {
    const level: string = this.deriveHomeSafety();
    const open: AlertItem[] = this.openAlerts();
    const d = new HeroData();

    if (this.role === 'grid_member') {
      const visit: AlertItem[] = open.filter((a: AlertItem) => a.visit && a.level >= 2);
      d.level = visit.length > 0 ? 'watch' : 'normal';
      d.label = '今天';
      d.small = true;
      d.actions = false;
      d.concl = visit.length > 0 ? visit.length.toString() + ' 户需上门' : '今天不用上门';
      d.sub = visit.length > 0
        ? (this.elderLine() + ' · ' + fmtClock(visit[0].ts) + ' ' + typeOf(visit[0].type).name)
        : '有需要上门的告警时，会出现在这里';
      return d;
    }
    if (this.role === 'property') {
      const off: number = (this.deviceOffline() ? 1 : 0) + (this.sensorOffline ? 1 : 0);
      const need: AlertItem[] = open.filter((a: AlertItem) => this.visible(a) && a.level === 3);
      if (need.length > 0) {
        d.level = 'critical';
        d.label = '本小区';
        d.small = true;
        d.actions = false;
        d.concl = need.length.toString() + ' 户需要立刻到现场';
        d.sub = typeOf(need[0].type).name + ' · ' + this.elderLine();
        return d;
      }
      d.level = off > 0 ? 'watch' : 'normal';
      d.label = '本小区';
      d.small = true;
      d.actions = false;
      d.concl = off > 0 ? off.toString() + ' 台设备离线' : '全部在线';
      // 台数只能来自服务端设备列表：以前这里写死「12 台设备在线」，看一眼就知道是假的
      d.sub = off > 0 ? '消防与燃气无异常 · 离线设备已通知巡检'
        : (this.real.devices.length > 0
          ? this.real.devices.length.toString() + ' 台设备在线 · 消防与燃气无异常'
          : '消防与燃气无异常');
      return d;
    }

    if (level === 'critical') {
      const p: AlertItem | null = this.pickPrimary(open);
      d.level = 'critical';
      d.label = '当前状态';
      d.small = false;
      d.actions = !this.heroLater;
      d.concl = '需要处理';
      d.sub = p !== null ? (typeOf(p.type).name + '尚未确认') : '有告警尚未确认';
      return d;
    }
    if (level === 'restricted') {
      // 「离线 12 分钟」不能写死：用服务端最后上报时刻算，没上报过就直说
      const sub: string = '设备已离线（' + this.lastSeenText() + '），这段时间的状态无法确认';
      d.level = 'restricted';
      d.label = '当前状态';
      d.concl = '监测受限';
      d.sub = sub;
      return d;
    }
    if (level === 'watch') {
      const stale: AlertItem[] = open.filter((a: AlertItem) =>
        a.level === 3 && a.state === 'ACKED' && (Date.now() - a.ackedAt) > 30 * MIN);
      if (stale.length > 0) {
        d.level = 'watch';
        d.concl = '值得留意';
        d.sub = stale.length.toString() + ' 条告警处置中，请补充处置结果';
        return d;
      }
      const w: AlertItem[] = open.filter((a: AlertItem) => a.level <= 2);
      d.level = 'watch';
      d.concl = '值得留意';
      d.sub = w.length > 0 ? w[0].why : '有一条记录值得看一下';
      return d;
    }
    d.level = 'normal';
    d.concl = '一切正常';
    const act: number = this.todayActivityCount();
    // 次数只能来自服务端统计：以前写死「今天已记录 12 次活动」，是纯假数据
    d.sub = act >= 0 ? ('今天已记录 ' + act.toString() + ' 次活动，环境正常')
      : '环境正常；今天还没有活动记录';
    return d;
  }

  /* ============================================================
     动作
     ============================================================ */
  touch(): void {
    this.alerts = this.alerts.slice();
  }

  go(route: string, sub: string = ''): void {
    if (route === 'privacy') {
      this.privacyView = sub === '' ? 'main' : sub;
    }
    if (route === 'device') {
      this.backTo = this.route === 'me' ? 'me' : 'home';
    }
    if (route === 'matrix') {
      this.backTo = this.route === 'me' ? 'me' : 'privacy';
    }
    if (route === 'members') {
      this.backTo = 'me';
    }
    if (route === 'report') {
      // 从简报页进来就回简报，从「我的」进来就回「我的」
      this.backTo = this.route === 'me' ? 'me' : 'brief';
    }
    if (route === 'threshold') {
      this.backTo = 'device';
    }
    this.route = route;
    if (route === 'home' || route === 'alerts' || route === 'brief' || route === 'me') {
      this.tab = route;
    }
    if (route === 'report') {
      // 进页面就拉一次；切周/月由按钮再拉
      this.loadReport();
    }
    if (route === 'threshold') {
      this.loadThresholds();
    }
    this.drawer = '';
    this.forceForbidden = false;
    if (route !== 'detail') {
      this.correctMode = false;
      this.formCode = '';
      this.formActual = '';
      this.formNote = '';
    }
    this.scroller.scrollEdge(Edge.Top);
  }

  back(): void {
    if (this.forceForbidden) {
      this.forceForbidden = false;
      this.route = this.tab;
      return;
    }
    if (this.route === 'device' || this.route === 'matrix' || this.route === 'access') {
      this.go(this.backTo);
      return;
    }
    if (this.route === 'members') {
      this.go('me');
      return;
    }
    if (this.route === 'profile') {
      this.go('me');
      return;
    }
    if (this.route === 'privacy' && this.privacyView !== 'main') {
      this.privacyView = 'main';
      this.scroller.scrollEdge(Edge.Top);
      return;
    }
    if (this.route === 'brief-history' || this.route === 'stats') {
      this.go('brief');
      return;
    }
    if (this.route === 'report') {
      this.go(this.backTo);
      return;
    }
    if (this.route === 'threshold') {
      this.go('device');
      return;
    }
    if (this.route === 'detail' || this.route === 'result') {
      this.backToAlerts();
      return;
    }
    this.go(this.tab);
  }

  openDetail(id: string): void {
    this.detailId = id;
    this.route = 'detail';
    this.drawer = '';
    this.correctMode = false;
    this.formCode = '';
    this.formActual = '';
    this.formNote = '';
    this.scroller.scrollEdge(Edge.Top);
  }

  ack(id: string): void {
    const a: AlertItem | null = this.findAlert(id);
    if (a === null || a.state !== 'ALERTING') {
      return;
    }
    a.state = 'ACKED';
    a.ackedAt = Date.now();
    if (this.takeoverId === id) {
      this.takeoverId = '';
      stopAlarmVibration();
      // 用户已在 App 里确认，系统通知也撤掉，别留一条没用的横幅
      cancelAlert(a.serverId > 0 ? a.serverId : 1001);
    }
    this.touch();
    // 落服务端：ACK 是「我这就联系」的承诺，必须留痕（§8.4 不改事件终态）
    if (a.serverId > 0) {
      const sid: number = a.serverId;
      ackEvent(sid).then(() => {
        this.loadReal();
      }).catch(() => {
        this.getUIContext().getPromptAction().showToast({
          message: '已在本机标记，提交服务端失败，稍后自动重试',
          duration: 2200
        });
      });
    }
  }

  later(id: string): void {
    const a: AlertItem | null = this.findAlert(id);
    if (a === null) {
      return;
    }
    a.later = true;
    this.dismiss.set(id, new DismissRec(a.state, a.level));
    if (this.takeoverId === id) {
      this.takeoverId = '';
      stopAlarmVibration();
    }
    this.touch();
  }

  /**
   * 详情页的「我已知晓，稍后」。
   * 只改内部标记的话页面毫无变化，看起来就是按钮坏了，
   * 所以这里推迟提醒后退回预警列表，并给一条明确的提示。
   */
  laterFromDetail(): void {
    const id: string = this.detailId;
    if (id === '') {
      return;
    }
    this.later(id);
    this.correctMode = false;
    this.calling = false;
    this.detailId = '';
    this.route = 'alerts';
    this.touch();
    this.getUIContext().getPromptAction().showToast({
      message: '已推迟提醒 · 可在预警列表继续处置',
      duration: 2000
    });
  }

  heroLaterTap(): void {
    const p: AlertItem | null = this.pickPrimary(this.openAlerts());
    if (p !== null) {
      this.later(p.id);
    }
    this.heroLater = true;
    this.touch();
  }

  goPrimary(): void {
    const p: AlertItem | null = this.pickPrimary(this.openAlerts());
    if (p !== null) {
      this.openDetail(p.id);
    }
  }

  disposalOptions(): OptionItem[] {
    if (this.role === 'grid_member') {
      return [new OptionItem('visit_ok', '已上门查看，情况正常'),
        new OptionItem('visit_family', '已上门，已联系家属')];
    }
    if (this.role === 'property') {
      return [new OptionItem('onsite', '已现场处理'),
        new OptionItem('visit_family', '已上门，已联系家属'),
        new OptionItem('notify', '已通知物业主管')];
    }
    return [new OptionItem('call', '已电话确认'), new OptionItem('visit', '已请人上门'),
      new OptionItem('false', '系统误报'), new OptionItem('other', '其他')];
  }

  labelOf(code: string): string {
    const list: OptionItem[] = this.disposalOptions();
    for (let i = 0; i < list.length; i++) {
      if (list[i].code === code) {
        return list[i].label;
      }
    }
    /*
     * 兜底：不同角色看到的处置选项不同，但**已归档的记录是同一份**。
     * 网格员打开监护人填的「已上门处理」时必须读到中文，不能露出 visit 这种原始码。
     */
    if (code === 'visit' || code === 'visit_ok') {
      return '已请人上门';
    }
    if (code === 'onsite') {
      return '已现场处理';
    }
    if (code === 'visit_family') {
      return '已上门，已联系家属';
    }
    if (code === 'notify') {
      return '已通知物业主管';
    }
    if (code === 'call') {
      return '已电话确认';
    }
    if (code === 'false') {
      return '系统误报';
    }
    if (code === 'auto') {
      return '设备端已解除';
    }
    if (code === 'other' || code === '') {
      return '已处理';
    }
    return code;
  }

  canSubmit(): boolean {
    // 处置结论只能由监护人（含老人）填：网格员 / 物业是现场力量，服务端会 403
    if (this.role !== 'guardian') {
      return false;
    }
    if (this.appOffline) {
      return false;
    }
    if (this.formCode === '') {
      return false;
    }
    if (this.formCode === 'false' && this.formActual === '') {
      return false;
    }
    return true;
  }

  submitReason(): string {
    if (this.role !== 'guardian') {
      // 说清楚「为什么不能填」，而不是让按钮灰着让人以为坏了
      return '处置结论由监护人填写；您这边只需「' + this.detailAckLabel() + '」';
    }
    if (this.appOffline) {
      return '手机没有联网，联网后可以提交';
    }
    if (this.formCode === '') {
      return '请先选择处置结果';
    }
    if (this.formCode === 'false' && this.formActual === '') {
      return '选了「系统误报」后，还需要选一项实际情况';
    }
    return '提交后归档，可在详情页更正';
  }

  submitClear(): void {
    if (!this.canSubmit()) {
      return;
    }
    const a: AlertItem | null = this.findAlert(this.detailId);
    if (a === null) {
      return;
    }
    a.state = 'CLEARED';
    a.clearedAt = Date.now();
    a.disposal = new Disposal(this.formCode, this.labelOf(this.formCode), this.formActual,
      this.formNote, roleOf(this.role).person);
    this.resultId = a.id;
    this.formCode = '';
    this.formActual = '';
    this.formNote = '';
    this.correctMode = false;
    this.route = 'result';
    this.touch();
    // 提交服务端：写终态 + 归档安全日志（失败时 60 秒后的全量刷新会纠正本地状态）
    if (a.serverId > 0) {
      const sid: number = a.serverId;
      clearEvent(sid, this.serverResult(a.disposal === null ? 'other' : a.disposal.code),
        a.disposal === null ? '' : a.disposal.note)
        .then(() => {
          this.loadReal();
        })
        .catch(() => {
          this.getUIContext().getPromptAction().showToast({
            message: '处置结果提交失败，请检查网络后重试',
            duration: 2400
          });
        });
    }
    setTimeout(() => {
      if (this.route === 'result') {
        this.backToAlerts();
      }
    }, 1500);
  }

  backToAlerts(): void {
    this.alertsSeg = this.openCount() > 0 ? 'todo' : 'done';
    this.go('alerts');
  }

  setScene(v: string): void {
    this.alerts = this.alerts.filter((a: AlertItem) => a.state === 'CLEARED');
    this.takeoverId = '';
    stopAlarmVibration();
    this.gatewayOffline = false;
    this.sensorOffline = false;
    this.sensorPopup = false;
    this.lowBattery = false;
    this.heroLater = false;
    this.detailId = '';
    this.dismiss.clear();
    if (v === 'watch') {
      this.inject('TEMP', 'ALERTING');
    }
    if (v === 'critical') {
      this.inject('FALL', 'ALERTING');
    }
    if (v === 'restricted') {
      this.gatewayOffline = true;
    }
    this.alertsSeg = 'todo';
    this.touch();
  }

  inject(type: string, state: string): void {
    const a = new AlertItem(type, state, Date.now());
    if (this.takeoverLocked()) {
      a.arrivedDuringTakeover = true;
    }
    this.alerts = [a].concat(this.alerts);
    if (this.shouldTakeover(a) && !this.takeoverLocked()) {
      this.takeoverId = a.id;
      startAlarmVibration(CLOUD.vibrateMs, CLOUD.vibrateGapMs);
    }
    this.heroLater = false;
  }

  injectDemo(kind: string): void {
    if (kind === 'FALL') {
      this.inject('FALL', 'ALERTING');
    } else if (kind === 'SOS') {
      this.inject('SOS', 'ALERTING');
    } else if (kind === 'SMOKE') {
      this.inject('SMOKE', 'ALERTING');
    } else if (kind === 'K3') {
      this.inject('K3', 'ALERTING');
    } else if (kind === 'MULTI') {
      this.inject('INACTIVITY', 'ALERTING');
    } else if (kind === 'OFFLINE') {
      this.gatewayOffline = true;
      this.inject('OFFLINE', 'ALERTING');
    } else if (kind === 'SENSOR') {
      this.sensorOffline = true;
      // 家属看板上要给一句「先别据此判断状态」，只提示一次
      this.sensorPopup = true;
    } else if (kind === 'LOWBAT') {
      this.lowBattery = true;
    } else if (kind === 'APP_OFF') {
      this.appOffline = !this.appOffline;
    }
    this.touch();
  }

  resetDemo(): void {
    this.alerts = this.seedAlerts();
    this.devices = this.seedDevices();
    // 复位后把这批告警登记为「已知」：否则复位那一拍会把历史告警当成新到的，全弹一遍
    this.knownAlertIds = new Set<number>();
    for (let i = 0; i < this.alerts.length; i++) {
      if (this.alerts[i].serverId > 0) {
        this.knownAlertIds.add(this.alerts[i].serverId);
      }
    }
    this.alertBaseline = true;
    this.role = 'guardian';
    this.tab = 'home';
    this.route = 'home';
    this.backTo = 'me';
    this.takeoverId = '';
    stopAlarmVibration();
    this.gatewayOffline = false;
    this.sensorOffline = false;
    this.sensorPopup = false;
    this.lowBattery = false;
    this.appOffline = false;
    this.heroLater = false;
    this.detailId = '';
    this.resultId = '';
    this.alertsSeg = 'todo';
    this.privacyView = 'main';
    this.collectOpen = '';
    this.formCode = '';
    this.formActual = '';
    this.formNote = '';
    this.correctMode = false;
    this.drawer = '';
    this.briefSource = 'llm';
    this.briefIndex = 0;
    this.statsRange = '7d';
    this.deleteWord = '';
    this.deleteDone = false;
    this.exportDone = false;
    this.forceForbidden = false;
    this.filterRange = 'all';
    this.filterType = 'all';
    this.filterOpen = false;
    this.deviceAddOpen = false;
    this.deviceDelId = '';
    // 复位不碰登录态：登录态只由持久化 token 决定，不能在这里"强制已登录"
    this.loggedIn = isLoggedIn();
    this.loginMode = 'login';
    this.codeSent = false;
    this.codeWait = 0;
    this.dismiss.clear();
    this.touch();
  }

  /* ============================================================
     筛选
     ============================================================ */
  filterActive(): boolean {
    return this.filterRange !== 'all' || this.filterType !== 'all';
  }

  filterLabel(): string {
    const parts: string[] = [];
    if (this.filterRange === '3d') {
      parts.push('近 3 天');
    } else if (this.filterRange === '7d') {
      parts.push('近 7 天');
    } else if (this.filterRange === 'earlier') {
      parts.push('更早');
    }
    if (this.filterType !== 'all') {
      parts.push(typeOf(this.filterType).name);
    }
    return parts.length > 0 ? parts.join(' · ') : '全部';
  }

  inFilterRange(a: AlertItem): boolean {
    if (this.filterRange === 'all') {
      return true;
    }
    const age: number = Date.now() - a.ts;
    if (this.filterRange === '3d') {
      return age <= 3 * DAY;
    }
    if (this.filterRange === '7d') {
      return age <= 7 * DAY;
    }
    if (this.filterRange === 'earlier') {
      return age > 7 * DAY;
    }
    return true;
  }

  applyAlertFilter(list: AlertItem[]): AlertItem[] {
    if (!this.filterActive()) {
      return list;
    }
    return list.filter((a: AlertItem) => {
      if (this.filterType !== 'all' && a.type !== this.filterType) {
        return false;
      }
      return this.inFilterRange(a);
    });
  }

  groupByDay(list: AlertItem[]): DayGroup[] {
    const groups: DayGroup[] = [];
    list.forEach((a: AlertItem) => {
      const k: string = dayKey(a.ts);
      let hit: DayGroup | null = null;
      for (let i = 0; i < groups.length; i++) {
        if (groups[i].key === k) {
          hit = groups[i];
          break;
        }
      }
      if (hit === null) {
        const g = new DayGroup();
        g.key = k;
        g.items.push(a);
        groups.push(g);
      } else {
        hit.items.push(a);
      }
    });
    return groups;
  }

  /* ============================================================
     设备
     ============================================================ */
  devicesView(): DevView[] {
    return this.devices.map((d: DeviceItem) => {
      if (d.builtin === 'gateway') {
        return new DevView(d.id, d.name, d.room,
          this.deviceOffline() ? '最后数据 12 分钟前' : '1 分钟前有数据',
          this.deviceOffline() ? 'off' : 'on', d.custom);
      }
      if (d.builtin === 'sensor') {
        return new DevView(d.id, d.name, d.room,
          this.sensorOffline ? '最后数据 12 分钟前' : '1 分钟前有数据',
          this.sensorOffline ? 'off' : 'on', d.custom);
      }
      if (d.builtin === 'button') {
        return new DevView(d.id, d.name, d.room,
          this.lowBattery ? '电量 12% · 约可用 2 天' : '电量 82% · 正常',
          this.lowBattery ? 'low' : 'on', d.custom);
      }
      return new DevView(d.id, d.name, d.room, d.note, d.state, d.custom);
    });
  }

  deviceSummaryText(): string {
    const list: DevView[] = this.devicesView();
    // 先看服务端 /devices 的真实台账：那里的 online 已经是「90 秒内有上报」的结论，
    // 而不是影子表上那个掉电也不会变 0 的粘性标记。
    const realList: DeviceVo[] = this.real.devices;
    if (realList.length > 0) {
      let on: number = 0;
      for (let i = 0; i < realList.length; i++) {
        if (realList[i].online === true) {
          on = on + 1;
        }
      }
      if (on === 0) {
        return realList.length.toString() + ' 台离线 · 全部无数据';
      }
      if (on < realList.length) {
        return (realList.length - on).toString() + ' 台离线 · ' + on.toString() + ' 台在线';
      }
      return on.toString() + ' 台在线 · 全部正常';
    }
    // 服务端台账还没拉到时的兜底
    if (this.cloud.ok && this.cloud.deviceCount > 0) {
      const total: number = this.cloud.deviceCount;
      const on: number = this.cloud.onlineCount;
      if (on < total) {
        return (total - on).toString() + ' 台离线 · ' + on.toString() + ' 台在线';
      }
      return total.toString() + ' 台在线 · 全部正常';
    }
    if (list.length === 0) {
      return '还没有添加设备';
    }
    const off: number = list.filter((d: DevView) => d.state === 'off').length;
    const low: number = list.filter((d: DevView) => d.state === 'low').length;
    if (off > 0) {
      return off.toString() + ' 台离线 · ' + (list.length - off).toString() + ' 台在线';
    }
    if (low > 0) {
      return list.length.toString() + ' 台在线 · ' + low.toString() + ' 台电量偏低';
    }
    return list.length.toString() + ' 台在线 · 全部正常';
  }

  /* ============================================================
     其它派生数据
     ============================================================ */
  /**
   * 简报：近 3 天全部来自服务端 daily_briefing。
   * 指标 4 项与原型一致（活动次数 / 首次活动 / 最后一次 / 夜间起身），
   * 正文直接用服务端生成的 text —— 客户端不再拼任何文案。
   */
  briefList(): BriefData[] {
    const list: BriefData[] = [];
    for (let i = 0; i < this.real.briefs.length; i++) {
      const b: RealBrief = this.real.briefs[i];
      list.push(new BriefData(b.offset, [
        b.activityCount.toString(),
        b.firstActive === '' ? '—' : b.firstActive.substring(0, 5),
        b.lastActive === '' ? '—' : b.lastActive.substring(0, 5),
        b.nightWakeups.toString()
      ], [b.text]));
    }
    return list;
  }

  briefNow(): BriefData {
    const list: BriefData[] = this.briefList();
    if (list.length === 0) {
      // 空态：说明真实原因（没生成 / 连不上），不拿假文本顶上
      const why: string = this.realErr !== ''
        ? ('读不到简报：' + this.realErr)
        : '今天还没有简报。服务端会在活动数据积累后生成，可稍后再看。';
      return new BriefData(0, ['—', '—', '—', '—'], [why]);
    }
    return this.briefIndex < list.length ? list[this.briefIndex] : list[0];
  }

  /** 简报来源，直接透传服务端：llm | template | insufficient（不完整就走专门文案） */
  briefSrc(): string {
    const n: number = this.real.briefs.length;
    if (n === 0) {
      // 一份都没有 = 压根还没生成，既不是 AI 生成也不是离线模板，更不是「数据不足」
      //（数据不足是服务端算过之后给的结论，两者不能混为一谈）
      return 'none';
    }
    // 与 briefNow() 取同一份：briefIndex 越界时它会回落到第 0 份，
    // 这里必须跟着回落，否则会出现「正文是今天的、徽标却按另一天算」的错位
    return this.briefSrcAt(this.briefIndex < n ? this.briefIndex : 0);
  }

  briefSrcAt(idx: number): string {
    if (idx >= 0 && idx < this.real.briefs.length && this.real.briefs[idx].source !== '') {
      return this.real.briefs[idx].source;
    }
    return 'template';
  }

  collectItems(): CollectItem[] {
    return [
      new CollectItem('act', '活动情况', '人体感应 · 只记「有人动过」，不记画面', 'person',
        '判断今天是否有人正常活动。长时间没有活动，可能是身体不舒服或发生意外。',
        '原始记录 30 天，到期自动删除；每日汇总长期保留，但不含具体时刻。',
        '您（监护人）可以看；社区网格员与物业看不到。'),
      new CollectItem('env', '环境与燃气', '温度、湿度、燃气浓度 · 每 5 分钟一次', 'temp',
        '判断室内环境是否在舒适区间；燃气浓度超过爆炸下限的 10% 会立即报警。',
        '原始记录 30 天，到期自动删除；每日汇总长期保留。',
        '您（监护人）可以看；社区网格员与物业看不到。'),
      new CollectItem('door', '门窗状态', '开 / 关两个状态，不记录何时进出', 'door',
        '与活动情况配合，帮助判断「没活动」是不是因为人不在家。',
        '原始记录 30 天，到期自动删除。',
        '您（监护人）可以看；社区网格员与物业看不到。'),
      new CollectItem('button', '随身按钮', '按一下即报警 · 无线直连网关，不依赖手机', 'button',
        '老人不舒服、起不来时，按一下就能叫人，不用去够手机。按下后网关 1 秒内收到，立刻按紧急告警通知家人与物业。',
        '只记录「按下 / 未按下」和时间，不加录音；随告警记录一起保留 2 年。',
        '您（监护人）可以看；网格员与物业只在需要上门时看到这条求助。'),
      new CollectItem('event', '告警事件', '发生什么、什么时候、通知了谁', 'bell',
        '在需要的时候，让对的人知道。这是整个系统存在的理由。',
        '保留 2 年，供追溯与复盘。',
        '您（监护人）可以看；网格员仅看需要上门的；物业看消防燃气与需要到现场的紧急求助。')
    ];
  }

  deleteImpactDays(): number {
    const from: number = Date.parse(this.deleteFrom + 'T00:00:00');
    const to: number = Date.parse(this.deleteTo + 'T00:00:00');
    if (Number.isNaN(from) || Number.isNaN(to) || to < from) {
      return 0;
    }
    return Math.round((to - from) / DAY) + 1;
  }

  deleteImpactAlerts(): number {
    const from: number = Date.parse(this.deleteFrom + 'T00:00:00');
    const to: number = Date.parse(this.deleteTo + 'T00:00:00');
    if (Number.isNaN(from) || Number.isNaN(to) || to < from) {
      return 0;
    }
    return this.alerts.filter((a: AlertItem) => a.ts >= from && a.ts <= to + DAY).length;
  }

  matrixRows(): MatrixRow[] {
    return [
      new MatrixRow('guardian', '您（子女）', '✓', '', '✓', '', '✓'),
      new MatrixRow('grid_member', '社区网格员', '—', '', '✓', '', '—'),
      new MatrixRow('property', '物业值班', '✓', '', '✓', '', '—')
    ];
  }

  /**
   * 「谁看过我家数据」——服务端 authz_audit 的真实记录。
   * 服务端会把接口路径写成 GET /devices/{id}/shadow，这里翻成人话。
   */
  accessLogs(): AccessLog[] {
    const list: AccessLog[] = [];
    for (let i = 0; i < this.real.access.length; i++) {
      const a: AccessLogVo = this.real.access[i];
      const raw: number = a.at === undefined ? Number.NaN : Date.parse(a.at);
      const denied: boolean = a.denied === true;
      const who: string = (a.actor === undefined || a.actor === '' ? '未知账号' : a.actor)
        + (this.roleLabel(a.role === undefined ? '' : a.role));
      list.push(new AccessLog(Number.isNaN(raw) ? '' : fmtRel(raw), who,
        this.apiText(a.api === undefined ? '' : a.api, denied), denied));
    }
    return list;
  }

  roleLabel(role: string): string {
    if (role === 'GRID') {
      return '（网格员）';
    }
    if (role === 'PROPERTY') {
      return '（物业）';
    }
    if (role === 'GUARDIAN') {
      return '（家属）';
    }
    return '';
  }

  apiText(api: string, denied: boolean): string {
    let act: string = '';
    if (api.indexOf('shadow') >= 0) {
      act = '查看实时状态';
    } else if (api.indexOf('briefing') >= 0) {
      act = '查看照护简报';
    } else if (api.indexOf('events') >= 0) {
      act = '查看告警';
    } else if (api.indexOf('logs') >= 0) {
      act = '查看安全日志';
    } else if (api.indexOf('stats') >= 0) {
      act = '查看活动统计';
    } else {
      act = '访问 ' + api;
    }
    return denied ? (act + '，已拒绝') : act;
  }

  roleLine(): string {
    if (this.role === 'grid_member') {
      return '您的角色是「社区网格员」，只能查看需要上门处理的告警。';
    }
    if (this.role === 'property') {
      return '您的角色是「物业值班」，可查看设备在线状态、消防燃气告警，以及需要立刻到现场的紧急求助。';
    }
    return '这部分内容不在当前账号的查看范围内。';
  }

  tabList(): string[] {
    return roleOf(this.role).tabs;
  }

  tabLabel(k: string): string {
    if (k === 'home') {
      return '看板';
    }
    if (k === 'alerts') {
      return '预警';
    }
    if (k === 'brief') {
      return '简报';
    }
    return '我的';
  }

  titleText(): string {
    if (this.route === 'home') {
      if (this.role === 'grid_member') {
        return '今天要上门的';
      }
      if (this.role === 'property') {
        return '小区设备状态';
      }
      // 老人姓名来自服务端 device.elder_name；没登记就退回设备名，绝不写死「李奶奶家」
      return this.elderName() + '家';
    }
    if (this.route === 'alerts') {
      return '预警';
    }
    if (this.route === 'brief') {
      return '今日简报';
    }
    if (this.route === 'me') {
      return '我的';
    }
    if (this.route === 'profile') {
      return '个人信息';
    }
    if (this.route === 'device') {
      return '设备';
    }
    if (this.route === 'members') {
      return '成员与邀请';
    }
    if (this.route === 'stats') {
      return '活动规律';
    }
    if (this.route === 'detail') {
      return '告警详情';
    }
    if (this.route === 'result') {
      return '处置完成';
    }
    if (this.route === 'brief-history') {
      return '历史简报';
    }
    if (this.route === 'matrix') {
      return '角色与权限';
    }
    if (this.route === 'access') {
      return '最近访问';
    }
    if (this.route === 'privacy') {
      if (this.privacyView === 'collect') {
        return '采集什么';
      }
      if (this.privacyView === 'consent') {
        return '谁同意了';
      }
      if (this.privacyView === 'export') {
        return '导出数据';
      }
      if (this.privacyView === 'delete') {
        return '删除数据';
      }
      return '隐私与数据';
    }
    return '';
  }

  isMainRoute(): boolean {
    return this.route === 'home' || this.route === 'alerts'
      || this.route === 'brief' || this.route === 'me';
  }

  /* ============================================================
     根布局
     ============================================================ */
  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        this.Chrome()
        this.AlertNoticeBar()
        Scroll(this.scroller) {
          Column() {
            this.PageBody()
          }
          .width('100%')
          .padding({ left: 20, right: 20, bottom: 28 })
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        this.FooterBar()
        this.TabBar()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.th().canvas)

      if (this.demoFabVisible()) {
        this.DemoFab()
      }
      if (this.takeoverActive()) {
        this.TakeoverView()
      }
      if (this.sensorPopupActive()) {
        this.SensorPopupView()
      }
      if (this.drawer !== '') {
        this.DrawerView()
      }
      if (this.calling) {
        this.CallingView()
      }
    }
    .width('100%')
    .height('100%')
  }

  /* ============================================================
     顶栏 / 吸顶状态区
     ============================================================ */
  @Builder Chrome() {
    Column() {
      if (this.loggedIn) {
        this.TitleBar()
      }
      if (this.loggedIn && this.route !== 'result') {
        this.Banners()
      }
    }
    .width('100%')
    .backgroundColor(this.th().canvas)
    .zIndex(40)
  }

  @Builder TitleBar() {
    Row() {
      if (!this.isMainRoute() || this.forceForbidden) {
        Row() {
          Text('‹')
            .fontSize(30)
            .fontColor(this.th().text1)
            .margin({ top: -6 })
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .borderRadius(12)
        .onClick(() => {
          this.back();
        })
      }
      if (this.route === 'home' && this.role === 'guardian' && !this.forceForbidden && this.loggedIn) {
        // 监护人看板：标题位让给「在线 / 离线」状态章（与原型 .tb-online 一致）
        Row() {
          this.OnlineChip()
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Start)
      } else {
        Text(this.titleText())
          .fontSize(19)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: this.isMainRoute() && !this.forceForbidden ? 4 : 0 })
      }

      if (this.route === 'home' && !this.forceForbidden) {
        Text('更新于 ' + this.headerClock())
          .fontSize(13)
          .fontColor(this.th().text3)
        Row() {
          AppIcon({ name: this.th().isDark ? 'sun' : 'moon', iconSize: 22, color: this.th().text2 })
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .borderRadius(12)
        .onClick(() => {
          this.themeMode = this.th().isDark ? 'light' : 'dark';
        })
      }
      if (this.route === 'alerts' && !this.forceForbidden) {
        Text('共 ' + this.openCount().toString() + ' 条待处置')
          .fontSize(13)
          .fontColor(this.th().text3)
      }
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 12 })
    .alignItems(VerticalAlign.Center)
  }

  /** 在线 / 离线状态章：h28 绿扁圆 + 白点，离线改沉灰虚线（原型 .tb-online / .tb-online--off） */
  @Builder OnlineChip() {
    Row() {
      Row()
        .width(6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.deviceOffline() ? this.th().off
          : (this.th().isDark ? '#06281A' : '#FFFFFF'))
        .margin({ right: 7 })
      Text(this.deviceOffline() ? '离线' : '在线')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.deviceOffline() ? this.th().offStrong
          : (this.th().isDark ? '#06281A' : '#FFFFFF'))
    }
    .height(28)
    .padding({ left: 11, right: 13 })
    .borderRadius(14)
    .backgroundColor(this.deviceOffline() ? this.th().offSoft
      : (this.th().isDark ? '#2FBF71' : '#0B7C44'))
    .border({
      width: this.deviceOffline() ? 1 : 0,
      color: this.th().offLine,
      style: BorderStyle.Dashed
    })
    .alignItems(VerticalAlign.Center)
  }

  @Builder Banners() {
    Column() {
      if (this.appOffline) {
        Row() {
          Text('⚠').fontSize(13.5).fontColor(this.th().offStrong).margin({ right: 6 })
          Text('手机没有联网 · 显示的是 ' + fmtClock(Date.now() - 120000) + ' 的数据')
            .fontSize(13.5)
            .fontColor(this.th().offStrong)
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .backgroundColor(this.th().offSoft)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().offLine } })
      }
      if (this.ackedAlert() !== null && this.route !== 'detail') {
        Row() {
          Text('✓').fontSize(13.5).fontColor(this.th().brandText).margin({ right: 6 })
          Text('已确认 · 处置中')
            .fontSize(13.5)
            .fontColor(this.th().brandText)
            .layoutWeight(1)
          Text(this.ackedForText())
            .fontSize(13.5)
            .fontColor(this.th().brandText)
            .margin({ right: 10 })
          Text(this.role === 'guardian' ? '填写结果' : '查看进展')
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().brandText)
            .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
            .onClick(() => {
              const a: AlertItem | null = this.ackedAlert();
              if (a !== null) {
                this.openDetail(a.id);
              }
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .backgroundColor(this.th().brandSoft)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().brandLine } })
      }
      if ((this.route === 'home' || this.route === 'alerts' || this.route === 'device')) {
        this.DegradedBanner()
      }
    }
    .width('100%')
  }

  /** 轻提示条指向的那条告警 */
  noticeAlert(): AlertItem | null {
    if (this.noticeId === '') {
      return null;
    }
    return this.findAlert(this.noticeId);
  }

  /**
   * 「现场已解除、仍待确认」的轻提示条。
   *
   * 为什么不直接整屏：现场已经解除，红屏会骗人；但完全不提示更糟 ——
   * 老人按了 K3 又取消，家属（或网格员）事后才知道响过，就失去了求助的意义。
   */
  @Builder AlertNoticeBar() {
    if (this.noticeAlert() !== null) {
      Row() {
        Text('!')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().onBrand)
          .width(24)
          .height(24)
          .textAlign(TextAlign.Center)
          .borderRadius(12)
          .backgroundColor(this.th().brandFill)
          .margin({ right: 10 })

        Column() {
          Text(this.alertTitle(this.noticeAlert() as AlertItem) + ' · 现场已解除')
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(fmtClock((this.noticeAlert() as AlertItem).deviceClearedAt) + ' 解除，还没有人确认是否需要上门')
            .fontSize(12.5)
            .lineHeight(18)
            .fontColor(this.th().text3)
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text('查看')
          .fontSize(13.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().brandText)
          .margin({ left: 8 })
          .onClick(() => {
            const a: AlertItem | null = this.noticeAlert();
            this.noticeId = '';
            if (a !== null) {
              this.openDetail(a.id);
            }
          })
        Text('知道了')
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ left: 10 })
          .onClick(() => {
            this.noticeId = '';
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.th().brandSoft)
      .border({ width: { bottom: 1 }, color: { bottom: this.th().brandLine } })
    }
  }

  @Builder DegradedBanner() {
    if (this.deviceOffline()) {
      Row() {
        Text('◇').fontSize(14).fontColor(this.th().off).margin({ right: 8 })
        Text(this.elderLine() + ' · 设备离线 · ' + this.lastSeenText())
          .fontSize(14.5)
          .fontColor(this.th().offStrong)
          .layoutWeight(1)
        if (this.role === 'guardian') {
          // 排查页只对家属开放；网格员/物业点了会撞 403，干脆不给这个入口
          Text('排查')
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().offStrong)
            .decoration({ type: TextDecorationType.Underline, color: this.th().offStrong })
            .margin({ left: 8 })
            .onClick(() => {
              this.go('device');
            })
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 12 })
      .backgroundColor(this.th().offSoft)
      .border({ width: { bottom: 1 }, color: { bottom: this.th().offLine } })
    } else if (this.lowBattery && this.role === 'guardian') {
      // 换电池是家属的事，其他角色不出这条
      Row() {
        Text('▮').fontSize(14).fontColor(this.th().watch).margin({ right: 8 })
        Text('随身按钮电量 12%，请尽快更换电池')
          .fontSize(14.5)
          .fontColor(this.th().watchStrong)
          .layoutWeight(1)
        Text('查看')
          .fontSize(13.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().watchStrong)
          .decoration({ type: TextDecorationType.Underline, color: this.th().watchStrong })
          .margin({ left: 8 })
          .onClick(() => {
            this.go('device');
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 12 })
      .backgroundColor(this.th().watchSoft)
      .border({ width: { bottom: 1 }, color: { bottom: this.th().watchLine } })
    }
  }

  ackedForText(): string {
    const a: AlertItem | null = this.ackedAlert();
    if (a === null) {
      return '';
    }
    const now: number = this.nowMs;
    return '已 ' + Math.max(1, Math.round((now - a.ackedAt) / MIN)).toString() + ' 分钟';
  }

  elapsedText(ts: number): string {
    const now: number = this.nowMs;
    const s: number = Math.max(0, Math.floor((now - ts) / 1000));
    const m: number = Math.floor(s / 60);
    const r: number = s % 60;
    return (m < 10 ? '0' + m.toString() : m.toString()) + ':' + (r < 10 ? '0' + r.toString() : r.toString());
  }

  /* ============================================================
     底部动作栏 / Tab
     ============================================================ */
  @Builder FooterBar() {
    if (this.route === 'detail' && this.detailAlert() !== null) {
      this.DetailFooter()
    } else if (this.route === 'result') {
      Row() {
        this.BtnPrimary('回到预警列表')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 14 })
      .backgroundColor(this.th().surface)
      .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
    } else if (this.route === 'device' && this.lowBattery && this.role === 'guardian') {
      Row() {
        this.BtnPrimary('已更换电池')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 14 })
      .backgroundColor(this.th().surface)
      .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
    }
  }

  @Builder DetailFooter() {
    Column() {
      if (this.detailAlert() !== null) {
        if (this.detailState() === 'ALERTING') {
          Row() {
            Text(this.detailAckLabel())
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .width('100%')
          .height(52)
          .justifyContent(FlexAlign.Center)
          .borderRadius(14)
          .backgroundColor(this.th().crit)
          .onClick(() => {
            this.ack(this.detailId);
          })
          Text('我已知晓，稍后')
            .fontSize(15)
            .fontColor(this.th().text2)
            .width('100%')
            .height(40)
            .textAlign(TextAlign.Center)
            .margin({ top: 2 })
            .onClick(() => {
              this.laterFromDetail();
            })
          Text('这一步只是「我看到了」，处置结果在确认之后填。')
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 2 })
        } else if (this.correctMode) {
          Row() {
            this.BtnPrimary('保存更正')
          }
          .width('100%')
        } else if (this.detailState() === 'ACKED') {
          Row() {
            Text('提交处置结果')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.canSubmit() ? Color.White : this.th().textDisabled)
          }
          .width('100%')
          .height(52)
          .justifyContent(FlexAlign.Center)
          .borderRadius(14)
          .backgroundColor(this.canSubmit() ? this.th().brandFill : this.th().sunken)
          .onClick(() => {
            this.submitClear();
          })
          Text(this.submitReason())
            .fontSize(13.5)
            .fontColor(this.canSubmit() ? this.th().text3 : this.th().critStrong)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 8 })
        }
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 10, bottom: 14 })
    .backgroundColor(this.th().surface)
    .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
  }

  @Builder TabBar() {
    if (this.loggedIn && this.isMainRoute() && !this.forceForbidden) {
      Row() {
        ForEach(this.tabList(), (k: string) => {
          Column() {
            if (k === 'alerts' && this.openCount() > 0) {
              this.TabIconWithBadge(k)
            } else {
              AppIcon({
                name: k,
                iconSize: 22,
                color: this.tab === k ? this.th().brandIcon : this.th().text3,
                sw: 1.6
              })
            }
            Text(this.tabLabel(k))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.tab === k ? this.th().brandText : this.th().text3)
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .height(56)
          .onClick(() => {
            this.tab = k;
            this.route = k;
            this.forceForbidden = false;
            this.scroller.scrollEdge(Edge.Top);
          })
        }, (k: string) => k)
      }
      .width('100%')
      .height(56)
      .backgroundColor(this.th().surface)
      .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
    }
  }

  @Builder TabIconWithBadge(k: string) {
    Stack({ alignContent: Alignment.TopEnd }) {
      AppIcon({
        name: k,
        iconSize: 22,
        color: this.tab === k ? this.th().brandIcon : this.th().text3,
        sw: 1.6
      })
      Row() {
        Text(this.openCount() > 9 ? '9+' : this.openCount().toString())
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
      }
      .height(16)
      .constraintSize({ minWidth: 16 })
      .padding({ left: 4, right: 4 })
      .borderRadius(8)
      .backgroundColor(this.th().crit)
      .justifyContent(FlexAlign.Center)
      .offset({ x: 12, y: -6 })
    }
    .width(34)
    .height(24)
  }

  /* ============================================================
     通用小组件
     ============================================================ */
  @Builder Badge(kind: string, text: string) {
    Row() {
      Text(text)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.badgeFg(kind))
    }
    .height(24)
    .padding({ left: 9, right: 9 })
    .borderRadius(12)
    .backgroundColor(this.badgeBg(kind))
    .border({
      width: kind === 'todo' ? 1.5 : 1,
      color: this.badgeBorder(kind),
      style: kind === 'off' ? BorderStyle.Dashed : BorderStyle.Solid
    })
    .alignItems(VerticalAlign.Center)
  }

  badgeBg(kind: string): string {
    const t: Theme = this.th();
    if (kind === 'safe') {
      return t.safeSoft;
    }
    if (kind === 'watch') {
      return t.watchSoft;
    }
    if (kind === 'crit') {
      return t.crit;
    }
    if (kind === 'todo') {
      return t.surface;
    }
    if (kind === 'doing') {
      return t.brandSoft;
    }
    if (kind === 'done') {
      return t.sunken;
    }
    if (kind === 'off') {
      return t.offSoft;
    }
    return t.sunken;
  }

  badgeFg(kind: string): string {
    const t: Theme = this.th();
    if (kind === 'safe') {
      return t.safeStrong;
    }
    if (kind === 'watch') {
      return t.watchStrong;
    }
    if (kind === 'crit') {
      return '#FFFFFF';
    }
    if (kind === 'todo') {
      return t.critStrong;
    }
    if (kind === 'doing') {
      return t.brandText;
    }
    if (kind === 'done') {
      return t.text3;
    }
    if (kind === 'off') {
      return t.off;
    }
    return t.text2;
  }

  badgeBorder(kind: string): string {
    const t: Theme = this.th();
    if (kind === 'safe') {
      return t.safeLine;
    }
    if (kind === 'watch') {
      return t.watchLine;
    }
    if (kind === 'crit') {
      return t.crit;
    }
    if (kind === 'todo') {
      return t.crit;
    }
    if (kind === 'doing') {
      return t.brandLine;
    }
    if (kind === 'done') {
      return t.line;
    }
    if (kind === 'off') {
      return t.offLine;
    }
    return t.line;
  }

  @Builder SectionTitle(title: string, cnt: string) {
    Row() {
      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text3)
      if (cnt !== '') {
        Text(cnt)
          .fontSize(13)
          .fontColor(this.th().text3)
          .layoutWeight(1)
          .textAlign(TextAlign.End)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Bottom)
    .margin({ top: 22, bottom: 12 })
  }

  /**
   * 「传感器 N 个」标题。
   *
   * ⚠️ 不能写 `this.SectionTitle('传感器', this.sensors.length + ' 个')`：
   * @Builder 的值参数在首帧就被冻结，传感器加载完之后标题仍显示「0 个」，
   * 下面却已经列出了六行 —— 看着像数据错乱。数量必须在这里现算。
   */
  @Builder SensorSectionTitle() {
    Row() {
      Text('传感器')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text3)
      Text(this.sensors.length === 0 ? '还没有' : this.sensors.length.toString() + ' 个')
        .fontSize(13)
        .fontColor(this.th().text3)
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .alignItems(VerticalAlign.Bottom)
    .margin({ top: 22, bottom: 12 })
  }

  @Builder Hint(text: string) {
    Text(text)
      .fontSize(13)
      .lineHeight(20)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 8 })
  }

  @Builder TipBox(text: string, tone: string) {
    Text(text)
      .fontSize(14)
      .lineHeight(22)
      .fontColor(this.tipFg(tone))
      .width('100%')
      .padding({ left: 14, right: 14, top: 12, bottom: 12 })
      .borderRadius(10)
      .backgroundColor(this.tipBg(tone))
      .border({
        width: 1,
        color: this.tipBorder(tone),
        style: tone === 'off' ? BorderStyle.Dashed : BorderStyle.Solid
      })
      .margin({ top: 12 })
  }

  tipBg(tone: string): string {
    const t: Theme = this.th();
    if (tone === 'crit') {
      return t.critSoft;
    }
    if (tone === 'watch') {
      return t.watchSoft;
    }
    if (tone === 'off') {
      return t.offSoft;
    }
    return t.brandSoft;
  }

  tipFg(tone: string): string {
    const t: Theme = this.th();
    if (tone === 'crit') {
      return t.critStrong;
    }
    if (tone === 'watch') {
      return t.watchStrong;
    }
    if (tone === 'off') {
      return t.offStrong;
    }
    return t.text1;
  }

  tipBorder(tone: string): string {
    const t: Theme = this.th();
    if (tone === 'crit') {
      return t.critLine;
    }
    if (tone === 'watch') {
      return t.watchLine;
    }
    if (tone === 'off') {
      return t.offLine;
    }
    return t.brandLine;
  }

  @Builder BtnPrimary(label: string) {
    Text(label)
      .fontSize(17)
      .fontWeight(FontWeight.Medium)
      .fontColor(Color.White)
      .height(52)
      .width('100%')
      .padding({ left: 24, right: 24 })
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .linearGradient({ angle: 180, colors: this.th().gradBrand })
  }

  @Builder BtnSec(label: string) {
    Text(label)
      .fontSize(16)
      .fontColor(this.th().text1)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .border({ width: 1, color: this.th().lineStrong })
  }

  @Builder DetailRow(k: string, v: string) {
    Row() {
      Text(k)
        .fontSize(15)
        .fontColor(this.th().text2)
        .layoutWeight(1)
      Text(v)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .textAlign(TextAlign.End)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .alignItems(VerticalAlign.Center)
  }

  /* ============================================================
     页面装配
     ============================================================ */
  @Builder PageBody() {
    if (!this.loggedIn) {
      this.LoginView()
    } else if (this.noDevice() && this.route === 'home') {
      // 没有设备时看板换成说明页；「我的」仍然可进（要能退出登录 / 看邀请）
      this.NoDeviceView()
    } else if (this.forceForbidden) {
      this.ForbiddenView()
    } else if (this.route === 'home') {
      this.HomeView()
    } else if (this.route === 'alerts') {
      this.AlertsView()
    } else if (this.route === 'brief') {
      this.BriefView()
    } else if (this.route === 'brief-history') {
      this.BriefHistoryView()
    } else if (this.route === 'report') {
      this.ReportView()
    } else if (this.route === 'threshold') {
      this.ThresholdView()
    } else if (this.route === 'me') {
      this.MeView()
    } else if (this.route === 'profile') {
      this.ProfileView()
    } else if (this.route === 'device') {
      this.DeviceView()
    } else if (this.route === 'members') {
      this.MembersView()
    } else if (this.route === 'privacy') {
      this.PrivacyView()
    } else if (this.route === 'stats') {
      this.StatsView()
    } else if (this.route === 'matrix') {
      this.MatrixView()
    } else if (this.route === 'access') {
      this.AccessView()
    } else if (this.route === 'detail') {
      this.DetailView()
    } else if (this.route === 'result') {
      this.ResultView()
    }
  }

  /* ============================================================
     看板
     ============================================================ */
  @Builder HomeView() {
    if (this.role === 'guardian') {
      Row().height(10)
      this.MetricGrid()
      this.SectionTitle('今日照护简报', '')
      this.BriefTeaser()
      this.DeviceRow()
      // 作息基线的说明挪到这一页最底下，作为脚注，不再压在顶部
      this.Baseline()
    } else if (this.role === 'grid_member') {
      this.GridHome()
    } else {
      this.PropertyHome()
    }
  }

  /** 看板顶部的「当前状态」大卡已按需求下架（见 HomeView），实现保留以便回退 */
  @Builder HeroCard() {
    Column() {
      Row() {
        Row()
          .width(10)
          .height(10)
          .borderRadius(5)
          .backgroundColor(this.heroDotColor())
          .border({
            width: this.heroData().level === 'restricted' ? 1.5 : 0,
            color: this.th().off
          })
          .margin({ right: 8 })
        Text(this.heroData().label)
          .fontSize(13)
          .fontColor(this.heroSubColor(0.999))
          .layoutWeight(1)
        Text((this.appOffline ? '数据截至 ' : '更新于 ') + this.dataClock())
          .fontSize(13)
          .fontColor(this.heroSubColor(0.78))
      }
      .width('100%')
      .height(20)
      .alignItems(VerticalAlign.Center)

      Text(this.heroData().concl)
        .fontSize(this.heroData().small ? 40 : 48)
        .lineHeight(this.heroData().small ? 48 : 56)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.heroTextColor())
        .width('100%')
        .margin({ top: 12 })

      Text(this.heroData().sub)
        .fontSize(16)
        .lineHeight(25)
        .fontColor(this.heroSubColor(0.9))
        .width('100%')
        .margin({ top: 8 })

      if (this.heroData().actions) {
        Row()
          .width('100%')
          .height(1)
          .backgroundColor('#26FFFFFF')
          .margin({ top: 16, bottom: 14 })
        Row() {
          Text('查看并处置')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor('#0B1220')
            .height(48)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor(Color.White)
            .onClick(() => {
              this.goPrimary();
            })
          Text('稍后')
            .fontSize(15)
            .fontColor(Color.White)
            .height(48)
            .padding({ left: 14, right: 6 })
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.heroLaterTap();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 24, right: 24, top: 20, bottom: 20 })
    .borderRadius(20)
    .backgroundColor(this.heroBgColor())
    .linearGradient({ angle: 180, colors: this.heroGradColors() })
    .border({
      width: this.heroData().level === 'watch' ? 1 : (this.heroData().level === 'restricted' ? 1 : 0),
      color: this.heroData().level === 'restricted' ? this.th().line : this.th().lineSubtle,
      style: this.heroData().level === 'restricted' ? BorderStyle.Dashed : BorderStyle.Solid
    })
    .shadow({
      radius: 28,
      color: this.heroShadow(),
      offsetX: 0,
      offsetY: 12
    })
  }

  heroBgColor(): string {
    const lv: string = this.heroData().level;
    if (lv === 'normal') {
      return '#146EF0';
    }
    if (lv === 'critical') {
      return '#B3121F';
    }
    if (lv === 'watch') {
      return this.th().surface;
    }
    return this.th().sunken;
  }

  heroGradColors(): Array<[ResourceColor, number]> {
    const lv: string = this.heroData().level;
    if (lv === 'normal') {
      return this.th().gradHero;
    }
    if (lv === 'critical') {
      return this.th().gradCrit;
    }
    return [['#00000000', 0], ['#00000000', 1]];
  }

  heroTextColor(): string {
    const lv: string = this.heroData().level;
    if (lv === 'normal' || lv === 'critical') {
      return '#FFFFFF';
    }
    if (lv === 'watch') {
      return this.th().watchStrong;
    }
    return this.th().offStrong;
  }

  heroSubColor(alpha: number): string {
    const lv: string = this.heroData().level;
    if (lv === 'normal' || lv === 'critical') {
      return alpha > 0.9 ? '#FFFFFF' : '#CCFFFFFF';
    }
    return this.th().text3;
  }

  heroDotColor(): string {
    const lv: string = this.heroData().level;
    if (lv === 'normal') {
      return '#FFFFFF';
    }
    if (lv === 'critical') {
      return '#FFFFFF';
    }
    if (lv === 'watch') {
      return this.th().watchFill;
    }
    return '#00000000';
  }

  heroShadow(): string {
    const lv: string = this.heroData().level;
    if (lv === 'normal') {
      return '#550A4CBE';
    }
    if (lv === 'critical') {
      return '#8CAE1122';
    }
    return '#00000000';
  }

  @Builder Baseline() {
    if (this.deviceOffline()) {
      Row() {
        Text('网关离线期间，作息基线不更新')
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .layoutWeight(1)
        Text('说明')
          .fontSize(13)
          .fontColor(this.th().brandText)
          .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
          .onClick(() => {
            this.drawer = 'baseline';
          })
      }
      .width('100%')
      .padding({ top: 16, bottom: 10 })
      .alignItems(VerticalAlign.Center)
      .margin({ top: 10 })
      .border({ width: { top: 1 }, color: { top: this.th().offLine }, style: BorderStyle.Dashed })
    } else {
      Row() {
        Row() {
          ForEach(this.baselineDots(), (i: number) => {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .margin({ right: 3 })
              .backgroundColor(i < this.baselineOn() ? this.th().brandFill : this.th().lineStrong)
          }, (i: number) => i.toString())
        }
        .margin({ right: 8 })

        Text(this.baselineText())
          .fontSize(15)
          .fontColor(this.th().text2)
          .layoutWeight(1)
        Text('说明')
          .fontSize(13)
          .fontColor(this.th().brandText)
          .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
          .onClick(() => {
            this.drawer = 'baseline';
          })
      }
      .width('100%')
      .padding({ top: 16, bottom: 10 })
      .alignItems(VerticalAlign.Center)
      .margin({ top: 10 })
      .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
    }
  }

  metricItems(): MetricItem[] {
    const allMissing: boolean = this.deviceOffline();
    const actMissing: boolean = allMissing || this.sensorOffline;
    const mark: string = this.appOffline ? '截至 ' : '';
    // 云端读到了就整体用云端值，读不到保持原来的演示数据
    const live: boolean = this.cloud.ok;
    const c: CloudSnapshot = this.cloud;

    // 设备离线时，影子里的读数还在（只是不再更新）：
    // 这种情况下不能写「云端上报 · 正常」，那是把冻住的旧值当成了实时值。
    const stale: boolean = live && allMissing;
    const staleSub: string = this.lastSeenText();

    const a = new MetricItem();
    a.label = '最后活动';
    a.mid = true;
    a.value = live ? (c.lastActive !== '' ? c.lastActive : (stale ? '数据缺失' : '刚刚'))
      : (actMissing ? '数据缺失' : '3 分钟前');
    a.sub = live ? (stale ? staleSub : '安居鹤 · 客厅')
      : (actMissing ? mark + '12 分钟前 · 08:24' : '08:21 · 客厅');
    a.dim = live ? stale : actMissing;

    const b = new MetricItem();
    b.label = '终端温度';
    b.value = live && c.temp !== '' ? c.temp : '26.5';
    b.unit = '℃';
    b.sub = live ? (stale ? staleSub : '云端上报')
      : (allMissing ? mark + '12 分钟前 · 可能已变化' : '舒适');
    b.dim = live ? stale : allMissing;

    const d = new MetricItem();
    d.label = '终端湿度';
    d.value = live && c.humidity !== '' ? c.humidity : '58';
    d.unit = '%';
    d.sub = live ? (stale ? staleSub : '云端上报')
      : (allMissing ? mark + '12 分钟前' : '舒适');
    d.dim = live ? stale : allMissing;

    // 可燃气体：物模型单位是 ppm（量程 0~65535），阈值 500 ppm；超限时整卡转红并可点进详情
    const gasAlarm: AlertItem | null = this.activeGasAlert();
    const g = new MetricItem();
    g.label = '可燃气体';
    g.unit = CLOUD.gasUnit;
    if (live) {
      // 接了云端：红不红只看云端读数，告警只用来提供点进去的入口
      g.value = c.gas !== '' ? c.gas : '—';
      g.alarm = c.gasAlarm;
      g.sub = c.gasAlarm ? '超阈值 · 开窗关火' : (stale ? staleSub : '低于阈值 · 正常');
      // 设备离线时读数已经冻住，四张卡必须同一套「已冻结」样式（灰底 + 虚线框）。
      // 这里以前漏了 dim，gas 卡在离线时仍是白底实线，看起来像实时数据，
      // 和旁边的温度/湿度一深一浅对不上。
      g.dim = stale && !c.gasAlarm;
      if (gasAlarm !== null) {
        g.tapId = gasAlarm.id;
      }
    } else if (gasAlarm !== null) {
      // 演示态的这条烟雾告警没有真实读数，取一个明确高于阈值的值，避免「18 ppm 却说超阈值」
      g.value = Math.round(CLOUD.gasAlarmLevel * 1.24).toString();
      g.sub = '超阈值 · 开窗关火';
      g.alarm = true;
      g.tapId = gasAlarm.id;
    } else if (allMissing) {
      g.value = '数据缺失';
      g.mid = true;
      g.sub = mark + '12 分钟前 · 厨房';
      g.dim = true;
    } else {
      g.value = '0';
      g.sub = '正常';
    }

    // 原型看板是 2×2 四张卡，没有第 5 张：门窗 / 人体感应的信息不属于这一屏
    return [a, b, d, g];
  }

  /** 可燃气体走「烟雾 / 可燃气体」这台厨房探测器，只有未闭环的该类型告警才算报警 */
  activeGasAlert(): AlertItem | null {
    let hit: AlertItem | null = null;
    for (let i = 0; i < this.alerts.length; i++) {
      const a: AlertItem = this.alerts[i];
      if (a.type === 'SMOKE' && a.state !== 'CLEARED') {
        if (hit === null || a.ts > hit.ts) {
          hit = a;
        }
      }
    }
    return hit;
  }

  @Builder MetricGrid() {
    Row({ space: 14 }) {
      MetricCardItem({
        m: this.metricItems()[0], t: this.th(),
        onTap: (id: string) => { this.openDetail(id); }
      })
      MetricCardItem({
        m: this.metricItems()[1], t: this.th(),
        onTap: (id: string) => { this.openDetail(id); }
      })
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)

    Row({ space: 14 }) {
      MetricCardItem({
        m: this.metricItems()[2], t: this.th(),
        onTap: (id: string) => { this.openDetail(id); }
      })
      MetricCardItem({
        m: this.metricItems()[3], t: this.th(),
        onTap: (id: string) => { this.openDetail(id); }
      })
    }
    .width('100%')
    .margin({ top: 14 })
    .alignItems(VerticalAlign.Top)
  }

  @Builder BriefTeaser() {
    Column() {
      Row() {
        Text('今日简报')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .layoutWeight(1)
        // ⚠️ 这里**不能**调 this.Badge(...)：Badge 也是 @Builder，参数按值传递，
        // 首帧渲染时 real.briefs 还是空的 → 算出「暂无简报」就永久冻结，
        // 之后数据到了也不会变（简报页因为进页面时重建，所以是对的）。
        // 直接把徽标的 UI 内联展开，让它能随 this.real 刷新。
        Row() {
          Text(this.briefBadgeText(this.briefSrc()))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.badgeFg(this.briefBadgeKind(this.briefSrc())))
        }
        .height(24)
        .padding({ left: 9, right: 9 })
        .borderRadius(12)
        .backgroundColor(this.badgeBg(this.briefBadgeKind(this.briefSrc())))
        .border({
          width: 1,
          color: this.badgeBorder(this.briefBadgeKind(this.briefSrc())),
          style: this.briefSrc() === 'template' ? BorderStyle.Dashed : BorderStyle.Solid
        })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .margin({ bottom: 10 })

      Text(this.briefNow().paras[0])
        .fontSize(17)
        .lineHeight(28)
        .fontColor(this.th().text1)
        .width('100%')

      Row() {
        Text('看全文')
          .fontSize(15)
          .fontColor(this.th().brandText)
          .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
          .onClick(() => {
            this.go('brief');
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .margin({ top: 10 })
    }
    .width('100%')
    .padding(20)
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
  }

  @Builder DeviceRow() {
    Row() {
      Column() {
        Text('设备')
          .fontSize(16)
          .fontColor(this.th().text1)
        Text(this.deviceSummaryText())
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 4, right: 4, top: 16, bottom: 16 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.go('device');
    })
  }

  /* ============================================================
     网格员 / 物业的看板
     ============================================================ */
  @Builder GridHome() {
    Row().height(10)
    this.SectionTitle('待上门清单', this.gridVisitList().length.toString() + ' 条')
    if (this.gridVisitList().length === 0) {
      this.TipBox('今天不用上门。有新任务会立刻通知您。', 'off')
    } else {
      ForEach(this.gridVisitList(), (a: AlertItem) => {
        this.AlertCard(a, true)
      }, (a: AlertItem) => this.alertRenderKey(a))
    }
    if (this.gridDoneList().length > 0) {
      this.SectionTitle('今天已处理', this.gridDoneList().length.toString() + ' 条')
      ForEach(this.gridDoneList(), (a: AlertItem) => {
        this.AlertCard(a, true)
      }, (a: AlertItem) => this.alertRenderKey(a))
    }
  }

  gridVisitList(): AlertItem[] {
    return this.sortAlerts(this.alerts.filter((a: AlertItem) => this.visible(a) && a.state !== 'CLEARED'));
  }

  gridDoneList(): AlertItem[] {
    return this.sortAlerts(this.alerts.filter((a: AlertItem) => this.visible(a) && a.state === 'CLEARED'))
      .slice(0, 2);
  }

  @Builder PropertyHome() {
    Row().height(10)
    Row({ space: 14 }) {
      Column() {
        Text('在线设备').fontSize(15).fontColor(this.th().text2)
        Blank()
        Row() {
          Text((this.deviceTotal() - this.offlineCount()).toString())
            .fontSize(40)
            .fontColor(this.th().text1)
          Text('台').fontSize(15).fontColor(this.th().text3).margin({ left: 3, bottom: 4 })
        }
        Text(this.offlineCount() > 0
          ? this.offlineCount().toString() + ' 台待巡检' : '全部正常')
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 4 })
      }
      .layoutWeight(1)
      .height(126)
      .padding(16)
      .alignItems(HorizontalAlign.Start)
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })

      Column() {
        Text('离线设备').fontSize(15).fontColor(this.th().text2)
        Blank()
        Row() {
          Text(this.offlineCount().toString())
            .fontSize(40)
            .fontColor(this.offlineCount() > 0 ? this.th().text1 : this.th().text3)
          Text('台').fontSize(15).fontColor(this.th().text3).margin({ left: 3, bottom: 4 })
        }
        Text(this.offlineCount() > 0 ? '已通知巡检' : '无需处理')
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 4 })
      }
      .layoutWeight(1)
      .height(126)
      .padding(16)
      .alignItems(HorizontalAlign.Start)
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
    }
    .width('100%')
    .margin({ top: 18 })

    this.SectionTitle('需要立刻到现场', this.gridVisitList().length.toString() + ' 条')
    if (this.gridVisitList().length === 0) {
      this.TipBox('现在没有需要到现场的事。有紧急求助或消防燃气告警，会立刻通知您。', 'off')
    } else {
      ForEach(this.gridVisitList(), (a: AlertItem) => {
        this.AlertCard(a, true)
      }, (a: AlertItem) => this.alertRenderKey(a))
    }

    this.SectionTitle('消防 / 燃气', '')
    Column() {
      if (this.devices.length === 0) {
        Column() {
          Text('还没有设备。到「我的 → 设备」添加后，这里会显示每台设备的燃气状态。')
            .fontSize(14)
            .lineHeight(22)
            .fontColor(this.th().text3)
            .padding(16)
            .width('100%')
        }
      } else {
        ForEach(this.devices, (d: DeviceItem) => {
          Row() {
            Row()
              .width(10)
              .height(10)
              .borderRadius(5)
              .backgroundColor(this.cloud.gasAlarm ? this.th().crit : this.th().safeFill)
              .margin({ right: 12 })
            Column() {
              Text(d.name).fontSize(16).fontColor(this.th().text1)
              Text(this.cloud.gasAlarm
                ? '可燃气体浓度异常 · 刚刚'
                : (d.note + (d.room === '' ? '' : ' · ' + d.room)))
                .fontSize(13.5)
                .fontColor(this.cloud.gasAlarm ? this.th().critStrong : this.th().text3)
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            if (this.cloud.gasAlarm) {
              this.Badge('crit', '异常')
            } else {
              this.Badge('safe', '正常')
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .alignItems(VerticalAlign.Center)
          .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
        }, (d: DeviceItem) => d.id)
      }
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)
  }

  /** 我在服务端绑定的设备台数（物业看板的「在线/离线」分母，不写死 12 台） */
  deviceTotal(): number {
    return this.real.devices.length;
  }

  /** 我的设备里离线几台：判据是服务端下发的 online，不用演示开关 */
  offlineCount(): number {
    let n: number = 0;
    for (let i = 0; i < this.real.devices.length; i++) {
      if (this.real.devices[i].online !== true) {
        n = n + 1;
      }
    }
    return n;
  }

  /** 有没有未闭环的火警：物业看板上的「消防 / 燃气」列表要跟着真实状态走 */
  fireOpen(): boolean {
    return this.alerts.some((a: AlertItem) => a.fire && a.state !== 'CLEARED');
  }

  /* ============================================================
     预警列表
     ============================================================ */
  todoFull(): AlertItem[] {
    return this.sortAlerts(this.alerts.filter((a: AlertItem) => this.visible(a) && a.state !== 'CLEARED'));
  }

  doneFull(): AlertItem[] {
    return this.sortAlerts(this.alerts.filter((a: AlertItem) => this.visible(a) && a.state === 'CLEARED'));
  }

  todoList(): AlertItem[] {
    return this.applyAlertFilter(this.todoFull());
  }

  doneList(): AlertItem[] {
    return this.applyAlertFilter(this.doneFull());
  }

  @Builder AlertsView() {
    Row() {
      this.AlertsSeg('todo')
      this.AlertsSeg('done')
    }
    .width('100%')
    .padding(4)
    .borderRadius(10)
    .backgroundColor(this.th().sunken)
    .margin({ top: 6, bottom: 10 })

    Row() {
      Text(this.filterRowText())
        .fontSize(13.5)
        .fontWeight(this.filterActive() ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.filterActive() ? this.th().text1 : this.th().text3)
        .layoutWeight(1)
        .maxLines(2)
      Text(this.filterOpen ? '收起筛选' : '按日期与类型筛选')
        .fontSize(13.5)
        .fontColor(this.th().brandText)
        .onClick(() => {
          this.filterOpen = !this.filterOpen;
        })
      if (this.filterActive()) {
        Text('清除')
          .fontSize(13.5)
          .fontColor(this.th().brandText)
          .margin({ left: 10 })
          .onClick(() => {
            this.filterRange = 'all';
            this.filterType = 'all';
          })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .margin({ bottom: this.filterOpen ? 12 : 8 })

    if (this.filterOpen) {
      this.FilterPanel()
    }

    if (this.alertsSeg === 'todo') {
      if (this.todoList().length === 0) {
        if (this.filterActive()) {
          this.FilterEmpty()
        } else {
          this.Empty('check', '今天没有需要处理的告警。',
            '系统仍在监测中 · 最近一次检查 ' + fmtClock(Date.now()), '有情况会立刻通知您')
        }
      } else {
        ForEach(this.groupByDay(this.todoList()), (g: DayGroup) => {
          this.SectionTitle(g.key, g.items.length.toString() + ' 条')
          ForEach(g.items, (a: AlertItem) => {
            this.AlertCard(a, true)
          }, (a: AlertItem) => this.alertRenderKey(a))
        }, (g: DayGroup) => g.key)
        this.Hint('按「等级 → 未处置优先 → 时间」排序，新告警不会让列表跳动。')
      }
    } else {
      if (this.doneList().length === 0) {
        if (this.filterActive()) {
          this.FilterEmpty()
        } else {
          this.Empty('info', '还没有处置记录。', '发生告警并处理完后，记录会出现在这里。', '')
        }
      } else {
        ForEach(this.groupByDay(this.doneList()), (g: DayGroup) => {
          this.SectionTitle(g.key, g.items.length.toString() + ' 条')
          ForEach(g.items, (a: AlertItem) => {
            this.AlertCard(a, true)
          }, (a: AlertItem) => this.alertRenderKey(a))
        }, (g: DayGroup) => g.key)
        Column() {
          Text('想按时间或类型找一条旧记录？')
            .fontSize(15)
            .fontColor(this.th().text2)
          Text('按日期与类型筛选')
            .fontSize(16)
            .fontColor(this.th().brandText)
            .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
            .margin({ top: 8 })
            .onClick(() => {
              this.filterOpen = true;
            })
        }
        .width('100%')
        .padding(18)
        .margin({ top: 6 })
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
      }
    }
  }

  filterRowText(): string {
    if (this.filterActive()) {
      return '筛选：' + this.filterLabel() + ' · 共 ' +
        (this.todoList().length + this.doneList().length).toString() + ' 条';
    }
    return '共 ' + (this.todoList().length + this.doneList().length).toString() + ' 条记录';
  }

  /**
   * 分段控件。注意：状态必须在 @Builder 内部直接读（this.alertsSeg），
   * 不能当参数传进来——@Builder 的参数是按值传递的，状态变了它不会刷新，
   * 表现就是「点了没反应，其实状态已经变了」。
   */
  @Builder AlertsSeg(key: string) {
    // ⚠️ 计数必须在 builder **内部**算，不能当参数传进来。
    // @Builder 的普通参数是按值传递的：初始化之后外部再变，builder 不会重新执行，
    // 于是「待处置 · 0」会一直定在首帧（那会儿数据还没拉到），
    // 而列表、右上角「共 N 条待处置」都是直接读状态的，所以会正常刷新 ——
    // 表现就是「明明列表里有 2 条，分段却写 0」。
    Text(key === 'todo'
      ? ('待处置 · ' + this.todoList().length.toString())
      : ('已闭环 · ' + this.doneList().length.toString()))
      .fontSize(15)
      .fontWeight(this.alertsSeg === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.alertsSeg === key ? this.th().text1 : this.th().text2)
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(8)
      .backgroundColor(this.alertsSeg === key ? this.th().surface : '#00000000')
      .shadow(this.alertsSeg === key
        ? { radius: 4, color: this.th().shadow1, offsetX: 0, offsetY: 1 }
        : { radius: 0, color: '#00000000', offsetX: 0, offsetY: 0 })
      .onClick(() => {
        this.alertsSeg = key;
      })
  }

  @Builder LoginSeg(label: string, key: string) {
    Text(label)
      .fontSize(15)
      .fontWeight(this.loginMode === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.loginMode === key ? this.th().text1 : this.th().text2)
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(8)
      .backgroundColor(this.loginMode === key ? this.th().surface : '#00000000')
      .shadow(this.loginMode === key
        ? { radius: 4, color: this.th().shadow1, offsetX: 0, offsetY: 1 }
        : { radius: 0, color: '#00000000', offsetX: 0, offsetY: 0 })
      .onClick(() => {
        this.loginMode = key;
        this.loginErr = '';
        if (key === 'login') {
          this.loginRole = '';
        }
      })
  }

  @Builder FilterPanel() {
    Column() {
      Row() {
        Text('按日期与类型筛选')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .layoutWeight(1)
        Text('收起')
          .fontSize(13.5)
          .fontColor(this.th().brandText)
          .onClick(() => {
            this.filterOpen = false;
          })
      }
      .width('100%')
      .margin({ bottom: 14 })

      Text('日期')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ bottom: 8 })

      Row() {
        this.FilterRangeItem('全部日期', 'all')
        this.FilterRangeItem('近 3 天', '3d')
        this.FilterRangeItem('近 7 天', '7d')
        this.FilterRangeItem('更早', 'earlier')
      }
      .width('100%')
      .padding(4)
      .borderRadius(10)
      .backgroundColor(this.th().sunken)
      .margin({ bottom: 18 })

      Text('类型')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ bottom: 8 })

      Flex({ wrap: FlexWrap.Wrap }) {
        this.FilterChip('全部类型', 'all')
        ForEach(TYPE_KEYS, (k: string) => {
          this.FilterChip(typeOf(k).name, k)
        }, (k: string) => k)
      }
      .width('100%')

      Row({ space: 10 }) {
        Text('重置')
          .fontSize(16)
          .fontColor(this.th().text1)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .border({ width: 1, color: this.th().lineStrong })
          .onClick(() => {
            this.filterRange = 'all';
            this.filterType = 'all';
          })
        Text('看结果')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .linearGradient({ angle: 180, colors: this.th().gradBrand })
          .onClick(() => {
            this.filterOpen = false;
          })
      }
      .width('100%')
      .margin({ top: 18 })

      this.Hint('筛选只影响您现在看到的范围，不会改变任何一条记录本身。')
    }
    .width('100%')
    .padding(18)
    .margin({ bottom: 16 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder FilterRangeItem(label: string, key: string) {
    Text(label)
      .fontSize(14)
      .fontWeight(this.filterRange === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.filterRange === key ? this.th().brandText : this.th().text2)
      .height(36)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(8)
      .backgroundColor(this.filterRange === key ? this.th().surface : '#00000000')
      .onClick(() => {
        this.filterRange = key;
      })
  }

  @Builder FilterChip(label: string, key: string) {
    Text(label)
      .fontSize(14)
      .fontColor(this.filterType === key ? this.th().brandText : this.th().text2)
      .fontWeight(this.filterType === key ? FontWeight.Medium : FontWeight.Normal)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .backgroundColor(this.filterType === key ? this.th().brandSoft : '#00000000')
      .border({
        width: 1,
        color: this.filterType === key ? this.th().brandLine : this.th().lineStrong
      })
      .onClick(() => {
        this.filterType = key;
      })
  }

  @Builder FilterEmpty() {
    Column() {
      Row() {
        AppIcon({ name: 'info', iconSize: 22, color: this.th().off, sw: 1.7 })
      }
      .width(44)
      .height(44)
      .borderRadius(12)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.th().offSoft)
      .margin({ bottom: 18 })

      Text('没有符合条件的记录。')
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
      Text('当前筛选：' + this.filterLabel())
        .fontSize(16)
        .fontColor(this.th().text2)
        .margin({ top: 8 })
      Text('清除筛选')
        .fontSize(16)
        .fontColor(this.th().brandText)
        .margin({ top: 16 })
        .decoration({ type: TextDecorationType.Underline, color: this.th().brandText })
        .onClick(() => {
          this.filterRange = 'all';
          this.filterType = 'all';
        })
    }
    .width('100%')
    .padding({ top: 60, bottom: 60 })
  }

  @Builder Empty(icon: string, title: string, sub: string, extra: string) {
    Column() {
      Row() {
        AppIcon({ name: icon, iconSize: 22, color: this.th().off, sw: 1.7 })
      }
      .width(44)
      .height(44)
      .borderRadius(12)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.th().offSoft)
      .margin({ bottom: 18 })

      Text(title)
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .textAlign(TextAlign.Center)
      Text(sub)
        .fontSize(16)
        .lineHeight(26)
        .fontColor(this.th().text2)
        .textAlign(TextAlign.Center)
        .margin({ top: 8 })
      if (extra !== '') {
        Text(extra)
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 10 })
      }
    }
    .width('100%')
    .padding({ top: 70, bottom: 70 })
    .alignItems(HorizontalAlign.Center)
  }

  /* ============================================================
     告警卡（3 档 × 4 态：待处置 / 处置中 / 已闭环 / 误报）
     ============================================================ */
  alertKind(a: AlertItem): string {
    if (a.state === 'CLEARED') {
      return 'done';
    }
    if (a.state === 'ACKED') {
      return 'acked';
    }
    return 'l' + a.level.toString();
  }

  alertBg(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return this.th().critSoft;
    }
    if (k === 'done') {
      return this.th().surface2;
    }
    return this.th().surface;
  }

  alertBorderColor(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return this.th().critLine;
    }
    if (k === 'done') {
      return this.th().lineSubtle;
    }
    return this.th().line;
  }

  alertBarWidth(a: AlertItem): number {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return 5;
    }
    if (k === 'l2') {
      return 4;
    }
    if (k === 'l1' || k === 'acked' || k === 'done') {
      return 3;
    }
    return 4;
  }

  alertBarColor(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return this.th().crit;
    }
    if (k === 'l2') {
      return this.th().watchFill;
    }
    if (k === 'acked') {
      return this.th().brandFill;
    }
    if (k === 'done') {
      return this.th().line;
    }
    return this.th().lineStrong;
  }

  cardWhy(a: AlertItem): string {
    if (this.role === 'grid_member') {
      return this.elderLine();
    }
    if (this.role === 'property') {
      return typeOf(a.type).room + ' · ' + this.elderAddr();
    }
    return a.why;
  }

  levelBadgeKind(a: AlertItem): string {
    if (a.state === 'CLEARED') {
      return (a.disposal !== null && a.disposal.code === 'false') ? 'ghost' : 'done';
    }
    if (a.level === 3) {
      return 'crit';
    }
    if (a.level === 2) {
      return 'watch';
    }
    return 'ghost';
  }

  levelBadgeText(a: AlertItem): string {
    if (a.state === 'CLEARED') {
      return (a.disposal !== null && a.disposal.code === 'false') ? '误报' : '已闭环';
    }
    if (a.level === 3) {
      return '紧急';
    }
    if (a.level === 2) {
      return '警告';
    }
    return '提示';
  }

  /**
   * 告警标题。
   *
   * 环境类是「一条 env 覆盖三项」的合并告警，具体哪一项由固件上报的 `cause` 决定：
   *   · gas  → 走 SMOKE 类型，标题本来就叫「烟雾 / 可燃气体异常」；
   *   · temp → 温度异常；
   *   · humi → 湿度异常；
   *   · 没有 cause（老固件）→ 只能说「环境异常」。
   *
   * 宁可说不清，也不能把猜测写成「温度 / 湿度异常」—— 这正是之前反复错的地方。
   */
  alertTitle(a: AlertItem): string {
    if (a.type === 'TEMP') {
      if (a.cause === 'temp') {
        return '温度异常';
      }
      if (a.cause === 'humi') {
        return '湿度异常';
      }
      return '环境异常';
    }
    return typeOf(a.type).name;
  }

  stateBadgeKind(a: AlertItem): string {
    if (a.state === 'ALERTING') {
      // 现场已解除的仍算待处置，但不再是"红色待办"，用处置中的视觉档
      return a.deviceClearedAt > 0 ? 'doing' : 'todo';
    }
    return 'doing';
  }

  alertTimeLine(a: AlertItem): string {
    if (a.state === 'ACKED' && a.level === 3 && this.role === 'guardian') {
      return fmtRel(a.ackedAt) + ' 您已确认';
    }
    // 现场已解除但仍待处置：必须把「解除」说出来。
    // 否则卡片上写着「待处理」、现场其实早就没事了，家属会误判紧急程度；
    // 反过来只写「已解除」又会让人以为处理完了 —— 所以两句都说。
    if (a.deviceClearedAt > 0 && a.state !== 'CLEARED') {
      // 「待您确认」只对能确认的人说：网格员/物业没有处置权，别让他们以为要自己点
      return '现场 ' + fmtRel(a.deviceClearedAt) + ' 已解除 · '
        + (this.role === 'guardian' ? '待您确认' : '等家属确认');
    }
    return fmtRel(a.ts) + (this.role === 'guardian' ? ' · ' + typeOf(a.type).room : '');
  }

  alertActionLabel(a: AlertItem): string {
    if (a.state === 'ACKED') {
      // 处置结论只有监护人（含老人）能填；网格员 / 物业 ACK 之后只能看进展
      return this.role === 'guardian' ? '填写结果' : '查看进展';
    }
    if (this.role === 'grid_member') {
      return '我去了';
    }
    if (this.role === 'property') {
      return '我已知晓';
    }
    // 现场已解除：不用再「立即处理」，但需要人去确认到底发生了什么
    if (a.deviceClearedAt > 0) {
      return '去确认';
    }
    if (a.level === 3) {
      return '立即处理';
    }
    return '去确认';
  }

  @Builder AlertCard(a: AlertItem, showAction: boolean) {
    Column() {
      Row() {
        Row() {
          AppIcon({
            name: typeOf(a.type).icon,
            iconSize: 19,
            color: this.alertIconColor(a),
            sw: 1.7
          })
        }
        .width(34)
        .height(34)
        .borderRadius(10)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.alertIconBg(a))
        .border({ width: 1, color: this.alertIconBorder(a) })
        .margin({ right: 10 })

        Text(this.alertTitle(a))
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.alertKind(a) === 'l3' ? this.th().critStrong : this.th().text1)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        this.Badge(this.levelBadgeKind(a), this.levelBadgeText(a))
        if (a.later && a.state !== 'CLEARED') {
          Row() {
            this.Badge('ghost', '已推迟')
          }
          .margin({ left: 6 })
        }
      }
      .width('100%')
      .margin({ bottom: 7 })
      .alignItems(VerticalAlign.Center)

      Text(this.cardWhy(a))
        .fontSize(14.5)
        .lineHeight(22)
        .fontColor(this.alertKind(a) === 'l3' ? this.th().text1 : this.th().text2)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Row() {
        if (a.state === 'ALERTING' || a.state === 'ACKED') {
          // 现场解除后仍是「待处置」，但徽标要说清现场已经没事了
          this.Badge(this.stateBadgeKind(a),
            a.deviceClearedAt > 0
              ? '现场已解除'
              : (a.state === 'ALERTING' ? '待处理' : '处置中'))
          Text(this.alertTimeLine(a))
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .margin({ left: 8 })
            .layoutWeight(1)
        } else {
          Text(this.alertTimeLine(a))
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .layoutWeight(1)
        }
        if (a.state === 'CLEARED') {
          Text((a.disposal !== null ? a.disposal.label : '已闭环')
            + (a.disposal !== null && a.disposal.by !== '' ? ' · ' + a.disposal.by : ''))
            .fontSize(13.5)
            .fontColor(this.th().text2)
        } else if (showAction) {
          Text(this.alertActionLabel(a))
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.alertKind(a) === 'l3' ? Color.White : this.th().text1)
            .height(38)
            .padding({ left: 16, right: 16 })
            .textAlign(TextAlign.Center)
            .borderRadius(10)
            .backgroundColor(this.alertActionBg(a))
            .border({
              width: this.alertKind(a) === 'l3' ? 0 : 1,
              color: a.state === 'ACKED' ? this.th().brandLine : this.th().lineStrong
            })
            .onClick(() => {
              this.openDetail(a.id);
            })
        }
      }
      .width('100%')
      .margin({ top: 10 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 14, right: 16, top: 14, bottom: 14 })
    .margin({ bottom: 14 })
    .borderRadius(14)
    .backgroundColor(this.alertBg(a))
    .border({
      width: { left: this.alertBarWidth(a), top: 1, right: 1, bottom: 1 },
      color: {
        left: this.alertBarColor(a),
        top: this.alertBorderColor(a),
        right: this.alertBorderColor(a),
        bottom: this.alertBorderColor(a)
      }
    })
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      if (showAction) {
        this.openDetail(a.id);
      }
    })
  }

  alertActionBg(a: AlertItem): string {
    if (this.alertKind(a) === 'l3') {
      return this.th().crit;
    }
    if (a.state === 'ACKED') {
      return '#00000000';
    }
    return '#00000000';
  }

  alertIconBg(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'acked') {
      return this.th().brandSoft;
    }
    if (k === 'done') {
      return this.th().sunken;
    }
    return this.th().surface;
  }

  alertIconBorder(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return this.th().critLine;
    }
    if (k === 'l2') {
      return this.th().watchLine;
    }
    if (k === 'acked') {
      return this.th().brandLine;
    }
    if (k === 'done') {
      return this.th().lineSubtle;
    }
    return this.th().line;
  }

  alertIconColor(a: AlertItem): string {
    const k: string = this.alertKind(a);
    if (k === 'l3') {
      return this.th().critStrong;
    }
    if (k === 'l2') {
      return this.th().watch;
    }
    if (k === 'acked') {
      return this.th().brandText;
    }
    if (k === 'done') {
      return this.th().text3;
    }
    return this.th().text2;
  }

  /* ============================================================
     简报
     ============================================================ */
  /**
   * 简报徽标文案。三种「非 AI」来源必须分开说，别都归到"离线简报"：
   *   · `template`     规则模板生成（没接 LLM 或网络不可用）
   *   · `insufficient` 服务端算过，但活动数据不足以下结论
   *   · `none`         今天压根还没生成过简报
   */
  briefBadgeKind(src: string): string {
    if (src === 'template') {
      return 'off';
    }
    if (src === 'insufficient' || src === 'none') {
      return 'ghost';
    }
    return 'doing';
  }

  briefBadgeText(src: string): string {
    if (src === 'template') {
      return '离线简报';
    }
    if (src === 'insufficient') {
      return '数据不足';
    }
    if (src === 'none') {
      return '暂无简报';
    }
    return 'AI 生成';
  }

  /** 简报页脚注：来源不同，说法必须不同，不能对没生成过的简报说「生成于 21:00」 */
  briefFooter(): string {
    const src: string = this.briefSrc();
    if (src === 'template') {
      return '当前网络不可用，本简报由规则模板基于同一份数据生成';
    }
    if (src === 'none') {
      return '今天还没有生成简报。服务端会在每天 21:00、或活动数据足够之后生成。';
    }
    return '生成于 21:00 · 内容由 AI 归纳，不含医疗判断，请以实际观察为准';
  }

  @Builder BriefView() {
    Row() {
      Text(fmtDateLong(Date.now() - this.briefNow().offset * DAY))
        .fontSize(22)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .layoutWeight(1)
      this.Badge(this.briefBadgeKind(this.briefSrc()), this.briefBadgeText(this.briefSrc()))
    }
    .width('100%')
    .margin({ top: 4, bottom: 16 })
    .alignItems(VerticalAlign.Center)

    Column() {
      // 数据不足 / 还没生成：都不该摆出 4 个「—」的指标格，直接说清原因
      if (this.briefSrc() === 'insufficient' || this.briefSrc() === 'none') {
        Text(this.briefNow().paras[0])
          .fontSize(17)
          .lineHeight(29)
          .fontColor(this.th().text1)
          .width('100%')
      } else {
        Row() {
          ForEach(['活动', '首次', '末次', '夜起'], (label: string, idx: number) => {
            Column() {
              Text(this.briefNow().metrics[idx])
                .fontSize(24)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().text1)
              Text(label)
                .fontSize(13)
                .fontColor(this.th().text3)
                .margin({ top: 2 })
            }
            .layoutWeight(1)
            .border({
              width: { left: idx === 0 ? 0 : 1 },
              color: { left: this.th().lineSubtle }
            })
          }, (label: string) => label)
        }
        .width('100%')
        .padding({ bottom: 16 })
        .margin({ bottom: 18 })
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })

        ForEach(this.briefNow().paras, (p: string) => {
          Text(p)
            .fontSize(17)
            .lineHeight(29)
            .fontColor(this.th().text1)
            .width('100%')
            .margin({ bottom: 16 })
        }, (p: string) => p.substring(0, 8))

        Row()
          .width('100%')
          .height(1)
          .backgroundColor(this.th().lineSubtle)
          .margin({ top: 4, bottom: 20 })

        Text(this.briefFooter())
          .fontSize(13)
          .lineHeight(20)
          .fontColor(this.th().text3)
          .width('100%')
      }
    }
    .width('100%')
    .padding(20)
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({
      width: 1,
      color: this.briefSrc() === 'llm' ? this.th().line : this.th().offLine,
      style: this.briefSrc() === 'llm' ? BorderStyle.Solid : BorderStyle.Dashed
    })
    .alignItems(HorizontalAlign.Start)

    Column({ space: 12 }) {
      Text('历史数据')
        .fontSize(16)
        .fontColor(this.th().text1)
        .width('100%')
        .height(48)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .onClick(() => {
          this.go('stats');
        })
      Text('历史简报')
        .fontSize(16)
        .fontColor(this.th().text1)
        .width('100%')
        .height(48)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .onClick(() => {
          this.go('brief-history');
        })
      Text('周报 / 月报')
        .fontSize(16)
        .fontColor(this.th().text1)
        .width('100%')
        .height(48)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .onClick(() => {
          this.go('report');
        })
    }
    .width('100%')
    .margin({ top: 22 })
  }

  @Builder BriefHistoryView() {
    this.SectionTitle('最近的简报', this.briefList().length.toString() + ' 份')
    Column() {
      ForEach(this.briefList(), (b: BriefData, idx: number) => {
        Row() {
          Column() {
            Text(fmtDateLong(Date.now() - b.offset * DAY))
              .fontSize(16)
              .fontColor(this.th().text1)
            Text(idx === 0 ? '今天 21:00 生成' : '当晚 21:00 生成')
              .fontSize(13.5)
              .fontColor(this.th().text3)
              .margin({ top: 2 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          this.Badge(this.briefBadgeKind(this.briefSrcAt(idx)),
            this.briefBadgeText(this.briefSrcAt(idx)))
          Text('›')
            .fontSize(17)
            .fontColor(this.th().text3)
            .margin({ left: 8 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .alignItems(VerticalAlign.Center)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
        .onClick(() => {
          this.briefIndex = idx;
          this.go('brief');
        })
      }, (b: BriefData) => b.offset.toString())
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.Hint('简报每晚 21:00 生成；断网时由规则模板生成，结构与内容项完全一致。')
  }

  /* ============================================================
     周报 / 月报
     ============================================================ */

  /**
   * 只陈述事实：日均活动、告警构成、与基线的偏离。
   * 不做「健康评分」——设备离线、家里没人，都不是算法能下的结论。
   */
  @Builder ReportView() {
    this.SectionTitle('活动与提醒', this.reportMode === 'weekly' ? '近 7 天' : '近 30 天')

    Row({ space: 10 }) {
      Text('周报 · 7 天')
        .fontSize(14.5)
        .fontWeight(this.reportMode === 'weekly' ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.reportMode === 'weekly' ? this.th().brandText : this.th().text2)
        .padding({ left: 20, right: 20, top: 9, bottom: 9 })
        .borderRadius(999)
        .backgroundColor(this.reportMode === 'weekly' ? this.th().brandSoft : '#00000000')
        .border({
          width: this.reportMode === 'weekly' ? 1.5 : 1,
          color: this.reportMode === 'weekly' ? this.th().brandFill : this.th().lineStrong
        })
        .onClick(() => {
          this.switchReport('weekly');
        })
      Text('月报 · 30 天')
        .fontSize(14.5)
        .fontWeight(this.reportMode === 'monthly' ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.reportMode === 'monthly' ? this.th().brandText : this.th().text2)
        .padding({ left: 20, right: 20, top: 9, bottom: 9 })
        .borderRadius(999)
        .backgroundColor(this.reportMode === 'monthly' ? this.th().brandSoft : '#00000000')
        .border({
          width: this.reportMode === 'monthly' ? 1.5 : 1,
          color: this.reportMode === 'monthly' ? this.th().brandFill : this.th().lineStrong
        })
        .onClick(() => {
          this.switchReport('monthly');
        })
    }
    .width('100%')
    .margin({ top: 10 })

    if (this.reportErr !== '') {
      this.TipBox(this.reportErr, 'crit')
    }

    if (this.reportBusy && this.report === null) {
      Text('正在读取…')
        .fontSize(15)
        .fontColor(this.th().text3)
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 28, bottom: 28 })
    }

    if (this.report !== null) {
      Column() {
        Text(this.reportRange())
          .fontSize(13)
          .fontColor(this.th().text3)
          .width('100%')
        Row() {
          Text(this.reportAvg())
            .fontSize(34)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
          Text('次/天')
            .fontSize(14)
            .fontColor(this.th().text2)
            .margin({ left: 6, bottom: 5 })
        }
        .alignItems(VerticalAlign.Bottom)
        .width('100%')
        .margin({ top: 4 })
        Text(this.reportTrendText())
          .fontSize(14)
          .fontColor(this.reportTrendKind() === 'safe' ? this.th().safeStrong
            : (this.reportTrendKind() === 'watch' ? this.th().watchStrong : this.th().text2))
          .width('100%')
          .margin({ top: 6 })
      }
      .width('100%')
      .padding({ left: 18, right: 18, top: 16, bottom: 16 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .alignItems(HorizontalAlign.Start)

      this.SectionTitle('异常提醒', this.reportAlertTotal().toString() + ' 条')
      if (this.reportAlertRows().length === 0) {
        Text('这段时间没有记录到告警。')
          .fontSize(15)
          .fontColor(this.th().text2)
          .width('100%')
          .padding({ left: 18, right: 18, top: 16, bottom: 16 })
          .borderRadius(14)
          .backgroundColor(this.th().surface)
          .border({ width: 1, color: this.th().line })
      } else {
        Column() {
          ForEach(this.reportAlertRows(), (r: string[]) => {
            Row() {
              Text(r[0])
                .fontSize(15)
                .fontColor(this.th().text1)
                .layoutWeight(1)
              Text(r[1])
                .fontSize(15)
                .fontColor(this.th().text2)
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
            .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
          }, (r: string[]) => r[0])
        }
        .width('100%')
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)
      }

      if (this.reportBaselineText() !== '') {
        this.TipBox(this.reportBaselineText(), 'brand')
      }

      if (this.reportHighlights().length > 0) {
        this.SectionTitle('这段时间的要点', '')
        Column() {
          ForEach(this.reportHighlights(), (h: string) => {
            Row() {
              Text('·')
                .fontSize(15)
                .fontColor(this.th().text3)
                .margin({ right: 8 })
              Text(h)
                .fontSize(15)
                .fontColor(this.th().text1)
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 10, bottom: 10 })
            .alignItems(VerticalAlign.Top)
          }, (h: string) => h)
        }
        .width('100%')
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)
      }
    }

    this.Hint('日均按自然天数计算（7 / 30 天）；设备离线的时间不会被剔除，所以数值偏低时先看设备是否在线。')
  }

  /* ============================================================
     设备阈值（温度 / 湿度 / 可燃气）
     ============================================================ */

  /**
   * 只给家属改，不做「谁能改」的细粒度授权 —— 一户人家内部的事。
   * 界面必须同时显示「我设的值」和「设备实际生效的值」，
   * 两者不一致时（设备离线 / 刚重启）用户要能一眼看出来。
   */
  @Builder ThresholdView() {
    if (this.role !== 'guardian') {
      this.ForbiddenView()
    } else {
      this.TipBox('这里改的是开发板上真正用于判定的阈值。保存后由服务端下发，设备确认前不代表已生效。', 'brand')

      this.SectionTitle('设备实际生效', this.thr !== null && this.thr.status === 'APPLIED' ? '已确认' : '待确认')
      Column() {
        Text(this.thrAppliedText())
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .width('100%')
        Text(this.thr !== null && this.thr.appliedAt !== undefined && this.thr.appliedAt !== ''
          ? ('设备回报于 ' + this.thr.appliedAt)
          : '设备连上后会主动回报当前阈值')
          .fontSize(13)
          .fontColor(this.th().text3)
          .width('100%')
          .margin({ top: 4 })
      }
      .width('100%')
      .padding({ left: 18, right: 18, top: 16, bottom: 16 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .alignItems(HorizontalAlign.Start)

      if (this.thr !== null && this.thr.channelReady === false) {
        this.TipBox('服务端还没有配置 IoTDA 下发通道，现在保存只会记住期望值，设备收不到。', 'watch')
      }

      if (this.thr !== null && this.thr.cloudJudge === true
        && this.thr.status !== 'APPLIED' && this.thr.status !== 'DEFAULT') {
        this.TipBox('云端告警已按你设的值判定（设置立即生效）；设备端尚未确认，'
          + '设备上线或通道恢复后会自动同步。', 'brand')
      }

      this.SectionTitle('设置阈值', this.thrBusy ? '处理中…' : '')

      Column() {
        Row() {
          Column() {
            Text('温度上限')
              .fontSize(15)
              .fontColor(this.th().text1)
              .width('100%')
            Text('超过即判为环境异常；低温 0℃ 门槛不开放')
              .fontSize(12.5)
              .fontColor(this.th().text3)
              .width('100%')
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          TextInput({ text: this.thrTemp, placeholder: '40.0' })
            .type(InputType.Normal)
            .maxLength(5)
            .height(42)
            .width(86)
            .textAlign(TextAlign.End)
            .borderRadius(10)
            .backgroundColor(this.th().sunken)
            .fontSize(16)
            .fontColor(this.th().text1)
            .onChange((v: string) => {
              this.thrTemp = v;
            })
          Text('℃')
            .fontSize(14)
            .fontColor(this.th().text2)
            .margin({ left: 6 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })

        Row() {
          Column() {
            Text('湿度上限')
              .fontSize(15)
              .fontColor(this.th().text1)
              .width('100%')
            Text('南方的回南天很容易破 80%，按家里情况调')
              .fontSize(12.5)
              .fontColor(this.th().text3)
              .width('100%')
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          TextInput({ text: this.thrHumi, placeholder: '80.0' })
            .type(InputType.Normal)
            .maxLength(5)
            .height(42)
            .width(86)
            .textAlign(TextAlign.End)
            .borderRadius(10)
            .backgroundColor(this.th().sunken)
            .fontSize(16)
            .fontColor(this.th().text1)
            .onChange((v: string) => {
              this.thrHumi = v;
            })
          Text('%')
            .fontSize(14)
            .fontColor(this.th().text2)
            .margin({ left: 6 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })

        Row() {
          Column() {
            Text('可燃气上限')
              .fontSize(15)
              .fontColor(this.th().text1)
              .width('100%')
            Text('调高会推迟报警，建议保持 500 ppm 以下')
              .fontSize(12.5)
              .fontColor(this.th().text3)
              .width('100%')
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          TextInput({ text: this.thrGas, placeholder: '500' })
            .type(InputType.Normal)
            .maxLength(6)
            .height(42)
            .width(86)
            .textAlign(TextAlign.End)
            .borderRadius(10)
            .backgroundColor(this.th().sunken)
            .fontSize(16)
            .fontColor(this.th().text1)
            .onChange((v: string) => {
              this.thrGas = v;
            })
          Text('ppm')
            .fontSize(14)
            .fontColor(this.th().text2)
            .margin({ left: 6 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)

      if (this.thrErr !== '') {
        this.TipBox(this.thrErr, 'crit')
      }
      if (this.thrMsg !== '') {
        this.TipBox(this.thrMsg, this.thr !== null && this.thr.status === 'APPLIED' ? 'brand' : 'watch')
      }

      Text(this.thrBusy ? '下发中…' : '保存并下发')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .linearGradient({ angle: 180, colors: this.th().gradBrand })
        .opacity(this.thrBusy ? 0.6 : 1)
        .margin({ top: 16 })
        .onClick(() => {
          this.doSaveThresholds();
        })

      this.Hint('设备重启后会回到出厂默认值，并主动回报——所以这里的「实际生效」比「设置值」更可信。')
    }
  }

  /* ============================================================
     活动规律
     ============================================================ */
  /** 某天（N 天前）的活动次数，来自服务端 activity_daily；没有记录就是 0，不编数 */
  activityOf(daysAgo: number): number {
    const key: string = isoDate(Date.now() - daysAgo * DAY);
    for (let i = 0; i < this.real.stats.length; i++) {
      const s: StatsItemVo = this.real.stats[i];
      if (s.statDate === key) {
        return s.activityCount === undefined ? 0 : s.activityCount;
      }
    }
    return 0;
  }

  statsValues(): number[] {
    const out: number[] = [];
    if (this.statsRange === 'm') {
      // 本月 = 最近 4 周，每周 7 天合计
      for (let w = 3; w >= 0; w--) {
        let sum: number = 0;
        for (let d = 0; d < 7; d++) {
          sum = sum + this.activityOf(w * 7 + d);
        }
        out.push(sum);
      }
      return out;
    }
    const days: number = this.statsRange === '30d' ? 30 : 7;
    for (let i = days - 1; i >= 0; i--) {
      out.push(this.activityOf(i));
    }
    return out;
  }

  /** 今天 24 小时活动分布（服务端 activity_daily.hour_dist）；没有记录就是 24 个 0 */
  todayHourDist(): number[] {
    const key: string = isoDate(Date.now());
    for (let i = 0; i < this.real.stats.length; i++) {
      const s: StatsItemVo = this.real.stats[i];
      if (s.statDate === key && s.hourDist !== undefined && s.hourDist.length === 24) {
        return s.hourDist;
      }
    }
    const zeros: number[] = [];
    for (let i = 0; i < 24; i++) {
      zeros.push(0);
    }
    return zeros;
  }

  maxHour(): number {
    const d: number[] = this.todayHourDist();
    let m: number = 1;
    for (let i = 0; i < d.length; i++) {
      if (d[i] > m) {
        m = d[i];
      }
    }
    return m;
  }

  /** 「8月14日」：坐标轴日期，跟着今天走，不写死 */
  dateShort(daysAgo: number): string {
    const d: Date = new Date(Date.now() - daysAgo * DAY);
    return (d.getMonth() + 1).toString() + '月' + d.getDate().toString() + '日';
  }

  statsLabels(): string[] {
    if (this.statsRange === '30d') {
      return [];
    }
    if (this.statsRange === 'm') {
      return ['第 1 周', '第 2 周', '第 3 周', '第 4 周'];
    }
    const labels: string[] = [];
    const wk: string = '日一二三四五六';
    for (let i = 6; i >= 0; i--) {
      const d: Date = new Date(Date.now() - i * DAY);
      labels.push(wk.charAt(d.getDay()));
    }
    return labels;
  }

  statsAvg(): number {
    const v: number[] = this.statsValues();
    if (v.length === 0) {
      return 0;
    }
    let sum: number = 0;
    for (let i = 0; i < v.length; i++) {
      sum = sum + v[i];
    }
    return Math.round(sum / v.length);
  }

  statsMax(): number {
    const v: number[] = this.statsValues();
    let max: number = 1;
    for (let i = 0; i < v.length; i++) {
      if (v[i] > max) {
        max = v[i];
      }
    }
    return max;
  }

  barHeight(v: number): number {
    const h: number = Math.round(v / this.statsMax() * 114);
    return h < 3 ? 3 : h;
  }

  @Builder StatsView() {
    Row() {
      this.StatsSeg('7d', '7 天')
      this.StatsSeg('30d', '30 天')
      this.StatsSeg('m', '月')
    }
    .width('100%')
    .padding(4)
    .borderRadius(10)
    .backgroundColor(this.th().sunken)
    .margin({ top: 6, bottom: 18 })

    this.SectionTitle('每日活动次数', '')
    Column() {
      Row({ space: this.statsValues().length > 12 ? 2 : 8 }) {
        ForEach(this.statsValues(), (v: number, idx: number) => {
          Column()
            .height(this.barHeight(v))
            .layoutWeight(1)
            .borderRadius(v > 12 ? 0 : 3)
            .backgroundColor(v < this.statsAvg() * 0.8 ? this.th().watchSoft : this.th().brandSoft)
            .border({
              width: 1,
              color: v < this.statsAvg() * 0.8 ? this.th().watchLine : this.th().brandLine
            })
        }, (v: number, idx: number) => idx.toString())
      }
      .width('100%')
      .height(120)
      .alignItems(VerticalAlign.Bottom)

      if (this.statsLabels().length > 0) {
        Row() {
          ForEach(this.statsLabels(), (l: string, idx: number) => {
            Text(l)
              .fontSize(12.5)
              .fontColor(this.statsValues()[idx] < this.statsAvg() * 0.8
                ? this.th().watchStrong : this.th().text3)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
          }, (l: string, idx: number) => l + idx.toString())
        }
        .width('100%')
        .margin({ top: 8 })
        .padding({ top: 8 })
        .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
      } else {
        Row() {
          Text(this.dateShort(29)).fontSize(12.5).fontColor(this.th().text3).layoutWeight(1)
          Text(this.dateShort(14)).fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.Center)
          Text(this.dateShort(0)).fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.End)
        }
        .width('100%')
        .margin({ top: 8 })
        .padding({ top: 8 })
        .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 18, bottom: 14 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })

    this.SectionTitle('活跃时段', '')
    Column() {
      Row({ space: 3 }) {
        ForEach(this.todayHourDist(), (v: number, idx: number) => {
          Column()
            .height(Math.max(3, Math.round(v / this.maxHour() * 114)))
            .layoutWeight(1)
            .borderRadius(1.5)
            .backgroundColor(this.th().brandSoft)
            .border({ width: 1, color: this.th().brandLine })
        }, (v: number, idx: number) => idx.toString())
      }
      .width('100%')
      .height(120)
      .alignItems(VerticalAlign.Bottom)

      Row() {
        Text('0').fontSize(12.5).fontColor(this.th().text3).layoutWeight(1)
        Text('6').fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.Center)
        Text('12').fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.Center)
        Text('18').fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.Center)
        Text('24').fontSize(12.5).fontColor(this.th().text3).layoutWeight(1).textAlign(TextAlign.End)
      }
      .width('100%')
      .margin({ top: 8 })
      .padding({ top: 8 })
      .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 18, bottom: 14 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })

    this.TipBox('周四活动量 18 次，低于近期均值 41 次。单日偏低常见，可能与休息或外出有关。若连续 3 天偏低会提醒您。', 'watch')
  }

  @Builder StatsSeg(key: string, label: string) {
    Text(label)
      .fontSize(15)
      .fontWeight(this.statsRange === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.statsRange === key ? this.th().text1 : this.th().text2)
      .height(36)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(8)
      .backgroundColor(this.statsRange === key ? this.th().surface : '#00000000')
      .onClick(() => {
        this.statsRange = key;
      })
  }

  /* ============================================================
     我的
     ============================================================ */
  @Builder MeView() {
    if (this.noDevice()) {
      // 没有设备时不要摆出「子女 / 监护人」那套设置 —— 那会让网格员以为自己变成了家属
      this.MeCard()
      this.InvitationsCard()

      Column() {
        Text('身份')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text3)
          .width('100%')
        Text(this.wantedRoleName() + ' · 待加入设备')
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .margin({ top: 6 })
        Text('身份要由设备主人邀请、并且您接受之后才生效；在那之前，这个账号看不到任何设备的数据。')
          .fontSize(13.5)
          .lineHeight(22)
          .fontColor(this.th().text3)
          .margin({ top: 4 })
          .width('100%')
      }
      .width('100%')
      .padding(20)
      .margin({ top: 4 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .alignItems(HorizontalAlign.Start)

      Column() {
        Text('退出登录')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().crit)
          .width('100%')
          .height(56)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.logout();
          })
      }
      .width('100%')
      .margin({ top: 22 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })

      this.Hint('换一个已被邀请的账号，或让家属在「成员与邀请」里把您加进来。')
    } else if (this.role === 'guardian') {
      this.MeCard()
      this.InvitationsCard()
      this.DeviceSwitchCard()

      this.SectionTitle('设置', '')
      Column() {
        this.RowLink('device', '设备', this.deviceSummaryText(), '', 'device', '')
        if (this.real.owner) {
          this.RowLink('lock', '成员与邀请',
            this.members.length.toString() + ' 位成员可看这台设备', '', 'members', '')
        }
        this.RowLink('chart', '周报 / 月报', '近 7 天与近 30 天的活动与告警', '', 'report', '')
        this.RowLink('shield', '隐私与数据', this.collectItems().length.toString() + ' 项采集中', '', 'privacy', '')
        this.RowLink('lock', '角色与权限', '子女 / 监护人', '', 'matrix', '')
        this.ThemeRow()
        this.RowNoop('info', '关于', '安居鹤 1.0.8 · 开发板 RK2206 → 物联网平台 → 本 App')
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)

      Column() {
        Text('退出登录')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().crit)
          .width('100%')
          .height(56)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.logout();
          })
      }
      .width('100%')
      .margin({ top: 22 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })

      this.Hint('这个家的状态，只在您授权的人之间可见。')
    } else {
      this.MeCard()
      this.InvitationsCard()
      this.DeviceSwitchCard()

      Column() {
        Text('我的角色')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text3)
          .width('100%')
        Text(roleOf(this.role).name)
          .fontSize(24)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .margin({ top: 6 })
        // 授权信息只能来自服务端：谁把您加进来的、哪一天，App 并不知道，就不编
        Text(this.real.deviceName === '' ? '由设备 owner 邀请加入'
          : ('当前设备：' + this.real.deviceName + '（' + this.memberRoleLabel(this.real.role) + '）'))
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 4 })
        Text('这个角色能看到什么 ›')
          .fontSize(16)
          .fontColor(this.th().brandText)
          .margin({ top: 6 })
          .onClick(() => {
            this.go('matrix');
          })
      }
      .width('100%')
      .padding(20)
      .margin({ top: 4 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .alignItems(HorizontalAlign.Start)

      this.SectionTitle('设置', '')
      Column() {
        this.NotifyRow()
        this.ThemeRow()
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)

      Column() {
        Text('退出登录')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().crit)
          .width('100%')
          .height(56)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.logout();
          })
      }
      .width('100%')
      .margin({ top: 22 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
    }
  }

  /**
   * 待接受的邀请。
   *
   * 为什么要「接受」这一步：邀请只是 owner 的意图，绑定要双方确认才生效 ——
   * 否则别人知道你设备的 deviceId 就能把告警推给他自己。有邀请就显示在最上面，
   * 否则网格员 / 物业永远不知道自己被加进来了。
   */
  @Builder InvitationsCard() {
    if (this.invitations.length > 0) {
      this.SectionTitle('待接受的邀请', this.invitations.length.toString() + ' 条')
      Column() {
        ForEach(this.invitations, (v: InvitationVo) => {
          Column() {
            Text(v.deviceName === undefined || v.deviceName === '' ? '一台设备' : v.deviceName)
              .fontSize(16)
              .fontColor(this.th().text1)
              .width('100%')
            Text('以「' + this.memberRoleLabel(v.role === undefined ? '' : v.role)
              + '」身份加入 · 接受后才能看到这台设备')
              .fontSize(13.5)
              .fontColor(this.th().text3)
              .margin({ top: 3 })
              .width('100%')
            Row() {
              Text('接受')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().onBrand)
                .height(40)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .borderRadius(10)
                .backgroundColor(this.th().brandFill)
                .onClick(() => {
                  const id: number = v.bindingId === undefined ? 0 : v.bindingId;
                  if (id > 0) {
                    this.acceptInvite(id);
                  }
                })
              Text('拒绝')
                .fontSize(15)
                .fontColor(this.th().text2)
                .height(40)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .borderRadius(10)
                .border({ width: 1, color: this.th().lineStrong })
                .margin({ left: 10 })
                .onClick(() => {
                  const id: number = v.bindingId === undefined ? 0 : v.bindingId;
                  if (id > 0) {
                    this.declineInvite(id);
                  }
                })
            }
            .width('100%')
            .margin({ top: 12 })
          }
          .width('100%')
          .padding(16)
          .alignItems(HorizontalAlign.Start)
          .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
        }, (v: InvitationVo) => (v.bindingId === undefined ? '' : v.bindingId.toString()))
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)
    }
  }

  /** 多设备切换：网格员 / 物业一个人照看多台，必须能换台看 */
  @Builder DeviceSwitchCard() {
    if (this.real.devices.length > 1) {
      this.SectionTitle('切换设备', this.real.devices.length.toString() + ' 台')
      Column() {
        ForEach(this.real.devices, (d: DeviceVo) => {
          Row() {
            Column() {
              Text(d.displayName === undefined || d.displayName === '' ? '监测终端' : d.displayName)
                .fontSize(16)
                .fontColor(this.th().text1)
              Text(this.memberRoleLabel(d.role === undefined ? '' : d.role) + ' · '
                + (d.online === true ? '在线' : '离线'))
                .fontSize(13.5)
                .fontColor(this.th().text3)
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            this.Badge(this.activeDeviceId === d.deviceId ? 'safe' : 'off',
              this.activeDeviceId === d.deviceId ? '当前' : '切换')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .alignItems(VerticalAlign.Center)
          .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
          .onClick(() => {
            this.switchDevice(d.deviceId === undefined ? '' : d.deviceId);
          })
        }, (d: DeviceVo) =>
          (d.deviceId === undefined ? '' : d.deviceId) + '|'
            + (d.online === true ? 'on' : 'off') + '|'
            + (this.activeDeviceId === d.deviceId ? 'a' : 'b'))
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)

      this.Hint('每台设备的告警、简报和处置记录都是独立的，切换后看到的是那一台的数据。')
    }
  }

  /** 邀请角色选择（只有 owner 能进到这一页） */
  @Builder InviteRoleBtn(code: string, label: string) {
    Text(label)
      .fontSize(14)
      .fontColor(this.inviteRole === code ? this.th().brandText : this.th().text2)
      .height(40)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .borderRadius(10)
      .backgroundColor(this.inviteRole === code ? this.th().brandSoft : this.th().surface)
      .border({ width: 1, color: this.inviteRole === code ? this.th().brandLine : this.th().line })
      .onClick(() => {
        this.inviteRole = code;
      })
  }

  /**
   * 成员与邀请。
   *
   * 三条硬规则（服务端同样会拒绝，界面只是提前说清楚）：
   *   · 只有 owner（设备主人）能邀请 / 移除；
   *   · 邀请是挂起状态（PENDING_ACCEPT），对方接受才生效；
   *   · 移除是逻辑解绑，历史告警与处置记录一条都不删（§8.12）。
   */
  @Builder MembersView() {
    if (!this.real.owner) {
      this.ForbiddenView()
    } else {
      this.SectionTitle('这台设备', this.real.deviceName === '' ? this.real.deviceId : this.real.deviceName)
      Text('同一块板子可以有多位成员：监护人看全部并做处置；社区网格员只看需要上门的三类（跌倒 / 求助 / 烟雾燃气）；物业值班只看消防燃气。手机号不随成员列表下发。')
        .fontSize(14)
        .lineHeight(23)
        .fontColor(this.th().text2)
        .width('100%')
        .padding(16)
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })

      this.SectionTitle('成员', this.members.length.toString() + ' 位')
      if (this.members.length === 0) {
        this.Empty('lock', '还没有其他成员。', '点下面的「邀请成员」，用对方的手机号发一条邀请；对方接受后才会生效。', '')
      } else {
        Column() {
          ForEach(this.members, (m: BindingMemberVo) => {
            Row() {
              Column() {
                Text(m.nickname === undefined || m.nickname === '' ? '未命名账号' : m.nickname)
                  .fontSize(16)
                  .fontColor(this.th().text1)
                Text(this.memberRoleLabel(m.role === undefined ? '' : m.role)
                  + (m.owner === true ? ' · 设备 owner' : '')
                  + (m.state === 'PENDING_ACCEPT' ? ' · 等待接受' : ''))
                  .fontSize(13.5)
                  .fontColor(this.th().text3)
                  .margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              if (m.owner !== true) {
                Text('移除')
                  .fontSize(14)
                  .fontColor(this.th().text3)
                  .onClick(() => {
                    const id: number = m.bindingId === undefined ? 0 : m.bindingId;
                    if (id > 0) {
                      this.removeMember(id);
                    }
                  })
              }
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .alignItems(VerticalAlign.Center)
            .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
          }, (m: BindingMemberVo) => (m.bindingId === undefined ? '' : m.bindingId.toString()) + '|'
            + (m.state === undefined ? '' : m.state))
        }
        .width('100%')
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)
      }

      if (this.inviteOpen) {
        Column() {
          Text('对方的手机号')
            .fontSize(13)
            .fontColor(this.th().text3)
            .width('100%')
          TextInput({ text: this.invitePhone, placeholder: '11 位手机号（对方需先注册）' })
            .type(InputType.PhoneNumber)
            .height(48)
            .width('100%')
            .margin({ top: 8 })
            .borderRadius(10)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .fontSize(16)
            .fontColor(this.th().text1)
            .placeholderColor(this.th().text3)
            .maxLength(11)
            .onChange((v: string) => {
              this.invitePhone = v;
            })

          Text('以什么身份加入')
            .fontSize(13)
            .fontColor(this.th().text3)
            .width('100%')
            .margin({ top: 16 })
          Row() {
            this.InviteRoleBtn('GUARDIAN', '监护人')
            this.InviteRoleBtn('GRID', '网格员')
            this.InviteRoleBtn('PROPERTY', '物业')
          }
          .width('100%')
          .margin({ top: 8 })

          Row() {
            Text(this.inviteBusy ? '发送中…' : '发送邀请')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.th().onBrand)
              .height(44)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .borderRadius(10)
              .backgroundColor(this.inviteBusy ? this.th().lineStrong : this.th().brandFill)
              .onClick(() => {
                this.submitInvite();
              })
            Text('取消')
              .fontSize(15)
              .fontColor(this.th().text2)
              .height(44)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .borderRadius(10)
              .border({ width: 1, color: this.th().lineStrong })
              .margin({ left: 10 })
              .onClick(() => {
                this.inviteOpen = false;
                this.invitePhone = '';
                this.memberMsg = '';
              })
          }
          .width('100%')
          .margin({ top: 16 })
        }
        .width('100%')
        .padding(16)
        .margin({ top: 14 })
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .alignItems(HorizontalAlign.Start)
      } else {
        Text('邀请成员')
          .fontSize(16)
          .fontColor(this.th().text1)
          .height(48)
          .width('100%')
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .border({ width: 1, color: this.th().lineStrong })
          .margin({ top: 14 })
          .onClick(() => {
            this.inviteOpen = true;
            this.memberMsg = '';
          })
      }

      if (this.memberMsg !== '') {
        this.Hint(this.memberMsg)
      }
      this.Hint('撤销用「移除」，不会删除历史：删设备 ≠ 删数据。')
    }
  }

  /** 通知分两类；不同角色关心的事不一样，标签跟着换 */
  notifyItems(): string[][] {
    if (this.role === 'property') {
      return [['task', '设备离线'], ['urgent', '消防燃气与紧急求助']];
    }
    if (this.role === 'grid_member') {
      return [['task', '新上门任务'], ['urgent', '升级为紧急']];
    }
    return [['task', '本家告警'], ['urgent', '升级为紧急']];
  }

  notifySummary(): string {
    const on: string[] = [];
    this.notifyItems().forEach((it: string[]) => {
      if (this.notifyOn(it[0])) {
        on.push(it[1]);
      }
    });
    return on.length > 0 ? '接收：' + on.join(' · ') : '已全部关闭';
  }

  notifyLabel(key: string): string {
    let out: string = '';
    this.notifyItems().forEach((it: string[]) => {
      if (it[0] === key) {
        out = it[1];
      }
    });
    return out;
  }

  notifyOn(key: string): boolean {
    const isTask: boolean = key === 'task';
    if (this.role === 'property') {
      return isTask ? this.notifyPropertyTask : this.notifyPropertyUrgent;
    }
    if (this.role === 'grid_member') {
      return isTask ? this.notifyGridTask : this.notifyGridUrgent;
    }
    return isTask ? this.notifyGuardianTask : this.notifyGuardianUrgent;
  }

  toggleNotify(key: string): void {
    const isTask: boolean = key === 'task';
    if (this.role === 'property') {
      if (isTask) {
        this.notifyPropertyTask = !this.notifyPropertyTask;
      } else {
        this.notifyPropertyUrgent = !this.notifyPropertyUrgent;
      }
    } else if (this.role === 'grid_member') {
      if (isTask) {
        this.notifyGridTask = !this.notifyGridTask;
      } else {
        this.notifyGridUrgent = !this.notifyGridUrgent;
      }
    } else {
      if (isTask) {
        this.notifyGuardianTask = !this.notifyGuardianTask;
      } else {
        this.notifyGuardianUrgent = !this.notifyGuardianUrgent;
      }
    }
  }

  @Builder NotifySheet() {
    this.SheetTitle('消息通知')
    Column() {
      this.NotifyOpt('task', this.notifyLabel('task'))
      this.NotifyOpt('urgent', this.notifyLabel('urgent'))
    }
    .width('100%')
    .margin({ top: 16 })

    Text('完成')
      .fontSize(16)
      .fontColor(this.th().text1)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(12)
      .border({ width: 1, color: this.th().lineStrong })
      .margin({ top: 8 })
      .onClick(() => {
        this.drawer = '';
      })
  }

  /** 我的页顶部账号卡：三个角色共用，右上角进个人信息 */
  @Builder MeCard() {
    Row() {
      this.AvatarDot(52)

      Column() {
        Text(this.myName)
          .fontSize(19)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
        Text(this.fmtPhone(this.myPhone))
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 2 })
        Text(this.meAddr())
          .fontSize(13.5)
          .lineHeight(22)
          .fontColor(this.th().text3)
          .margin({ top: 8 })
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 14 })

      Text('个人信息 ›')
        .fontSize(14)
        .fontColor(this.th().brandText)
        .onClick(() => {
          this.go('profile');
        })
    }
    .width('100%')
    .padding(20)
    .margin({ top: 4 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
  }

  /** 「消息通知」这一行：摘要必须在这里直接算，才能跟着开关一起刷新 */
  @Builder NotifyRow() {
    Row() {
      this.RowIcon('bell')
      Column() {
        Text('消息通知')
          .fontSize(16)
          .fontColor(this.th().text1)
        Text(this.notifySummary())
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 2 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .onClick(() => {
      this.drawer = 'notify';
    })
  }

  @Builder RowIcon(icon: string) {
    Row() {
      AppIcon({ name: icon, iconSize: 18, color: this.th().brandText, sw: 1.7 })
    }
    .width(34)
    .height(34)
    .borderRadius(10)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.th().brandSoft)
    .border({ width: 1, color: this.th().brandLine })
    .margin({ right: 12 })
  }

  @Builder RowLink(icon: string, title: string, sub: string, value: string, route: string, routeSub: string) {
    Row() {
      this.RowIcon(icon)
      Column() {
        Text(title)
          .fontSize(16)
          .fontColor(this.th().text1)
        if (sub !== '') {
          Text(sub)
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .margin({ top: 2 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      if (value !== '') {
        Text(value)
          .fontSize(13.5)
          .fontColor(this.th().text2)
          .margin({ right: 6 })
      }
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .onClick(() => {
      this.go(route, routeSub);
    })
  }

  @Builder RowNoop(icon: string, title: string, sub: string) {
    Row() {
      this.RowIcon(icon)
      Column() {
        Text(title)
          .fontSize(16)
          .fontColor(this.th().text1)
        if (sub !== '') {
          Text(sub)
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
  }

  @Builder ThemeRow() {
    Row() {
      this.RowIcon('moon')
      Text('主题')
        .fontSize(16)
        .fontColor(this.th().text1)
        .layoutWeight(1)
      Text(this.themeName())
        .fontSize(14)
        .fontColor(this.th().text2)
        .margin({ right: 6 })
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .onClick(() => {
      this.drawer = 'theme';
    })
  }

  @Builder DemoRow() {
    Row() {
      this.RowIcon('alert')
      Column() {
        Text('演示控制')
          .fontSize(16)
          .fontColor(this.th().text1)
        Text('切换家的状态、注入事件、切换角色')
          .fontSize(13.5)
          .fontColor(this.th().text3)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .onClick(() => {
      this.drawer = 'demo';
    })
  }

  logout(): void {
    this.loggedIn = false;
    // 必须清掉 token：否则换账号时还带着上一个人的凭证，接口会返回别人家的数据
    forgetToken();
    // 长连接同样要断：服务端是按旧 userId 注册的，不断会继续收到别人家的推送
    REALTIME.stop();
    this.real = new RealSnapshot();
    this.cloud = new CloudSnapshot();
    this.alerts = [];
    this.devices = [];
    this.invitations = [];
    this.members = [];
    this.activeDeviceId = '';
    this.wantedRole = '';
    this.role = 'guardian';
    this.noticeId = '';
    this.announcedClearedIds = new Set<number>();
    this.knownAlertIds = new Set<number>();
    this.alertBaseline = false;
    this.route = 'login';
    this.loginMode = 'login';
    this.loginPhone = '';
    this.loginCode = '';
    this.loginName = '';
    this.loginRole = '';
    this.loginErr = '';
    this.codeSent = false;
    this.codeWait = 0;
    this.drawer = '';
    // 登录页比「我的」短，不清滚动位置会停在底部，看着像白屏
    this.scroller.scrollEdge(Edge.Top);
  }

  /* ============================================================
     设备
     ============================================================ */
  @Builder CloudCard() {
    this.SectionTitle('云端数据', CLOUD.enabled ? (this.cloud.ok ? '服务端已连接' : '未连接') : '未启用')
    Column() {
      this.StatusRow('数据来源', this.cloudSourceText(), '', this.cloud.ok ? 'ok' : '')
      this.StatusRow('连接状态', this.cloudStateText(), '', this.cloud.ok ? 'ok' : 'warn')
      this.StatusRow('最近同步', this.cloud.ok ? fmtClock(this.cloud.updatedAt) : '—', '', '')
      this.StatusRow('设备',
        this.cloud.deviceName !== '' ? this.cloud.deviceName
          : (this.cloud.deviceId !== '' ? this.cloud.deviceId
            : (CLOUD.deviceId !== '' ? CLOUD.deviceId : '自动发现')), '', '')
      this.StatusRow('服务 / 鉴权',
        (this.cloud.serviceId !== '' ? this.cloud.serviceId : (CLOUD.serviceId !== '' ? CLOUD.serviceId : '—'))
          + ' · AK/SK 派生签名', '', '')
      this.StatusRow('最近上报',
        this.cloud.ok && this.cloud.lastActive !== ''
          ? (this.dataClock() + ' · ' + this.cloud.lastActive) : '—', '', '')
      this.StatusRow('报警输入',
        this.cloud.k3 === '' ? '—' : this.cloud.k3 + (this.cloud.k3Alarm ? ' · 已触发整屏报警' : ' · 正常'),
        '', this.cloud.k3Alarm ? 'crit' : (this.cloud.k3 === '' ? '' : 'ok'))
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    if (CLOUD.enabled) {
      Text(this.cloudBusy ? '同步中…' : '立即同步')
        .fontSize(16)
        .fontColor(this.th().text1)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .margin({ top: 14 })
        .onClick(() => {
          this.loadCloud();
        })
    } else {
      this.TipBox('服务端还没连上。打开 entry/src/main/ets/service/CloudConfig.ets，把 baseUrl 改成电脑的局域网地址（如 http://192.168.1.100:8080），确认手机和电脑连的是同一个 WiFi，再把 enabled 改成 true。', 'brand')
    }
  }

  @Builder DeviceView() {
    if (this.role !== 'guardian') {
      this.ForbiddenView()
    } else {
      this.SectionTitle('终端 · 开发板', this.real.devices.length.toString() + ' 台')

      // 阈值是板子真正用于判定的参数，入口放设备页，别藏到「我的」里
      Column() {
        this.RowLink('device', '判定阈值', '温度 / 湿度 / 可燃气（家属可改）', '', 'threshold', '')
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)
      .margin({ top: 10 })

      if (this.deviceAddOpen) {
        this.DeviceAddForm()
      }
      if (this.deviceEditId !== '') {
        this.DeviceEditForm()
      }
      if (this.deviceDelId !== '') {
        this.DeviceDelConfirm()
      }

      /*
       * 层级：一个终端（开发板）+ 它下面挂的多个传感器。
       *
       * 以前这一页是一张平铺列表，行里还带着演示用的「网关 / 传感器 / 按钮」假记录，
       * 看着像三个独立设备，其实是同一块板子。现在分两段显示：
       * 上面是终端（deviceId 就是板子），下面是它名下由上报自动建档的传感器。
       */
      if (this.real.devices.length === 0) {
        this.Empty('device', '这个家还没有连上开发板。',
          '添加一台后，这里会显示它的在线状态、最近上报，以及它下面挂的传感器。', '')
      } else {
        Column() {
          ForEach(this.real.devices, (dv: DeviceVo) => {
            Row() {
              Row()
                .width(10)
                .height(10)
                .borderRadius(5)
                .backgroundColor(dv.online === true ? this.th().safeFill : '#00000000')
                .border({ width: dv.online === true ? 0 : 1.5, color: this.th().off })
                .margin({ right: 12 })

              Column() {
                Text(dv.displayName === undefined || dv.displayName === '' ? '开发板' : dv.displayName)
                  .fontSize(16)
                  .fontColor(this.th().text1)
                Text((dv.installLocation === undefined || dv.installLocation === ''
                  ? '未标注安装位置' : dv.installLocation)
                  + ' · ' + (dv.online === true ? '最近上报中' : this.lastSeenText()))
                  .fontSize(13.5)
                  .fontColor(this.th().text3)
                  .margin({ top: 2 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              this.Badge(dv.online === true ? 'safe' : 'off', dv.online === true ? '在线' : '离线')
              Text('改名')
                .fontSize(14)
                .fontColor(this.th().brandText)
                .margin({ left: 8 })
                .onClick(() => {
                  this.deviceEditId = dv.deviceId === undefined ? '' : dv.deviceId;
                  this.deviceEditName = dv.displayName === undefined ? '' : dv.displayName;
                  this.deviceEditRoom = dv.installLocation === undefined ? '' : dv.installLocation;
                  this.deviceEditErr = '';
                  this.deviceAddOpen = false;
                })
              Text('移除')
                .fontSize(14)
                .fontColor(this.th().text3)
                .margin({ left: 8 })
                .onClick(() => {
                  this.deviceDelId = dv.deviceId === undefined ? '' : dv.deviceId;
                })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .alignItems(VerticalAlign.Center)
            .backgroundColor(dv.online === true ? '#00000000' : this.th().offSoft)
            .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
            .onClick(() => {
              // 多块板时点一下就能切到那一台（切台会清空上一台的告警与整屏状态）
              this.switchDevice(dv.deviceId === undefined ? '' : dv.deviceId);
            })
          }, (dv: DeviceVo) => (dv.deviceId === undefined ? '' : dv.deviceId) + '|'
            + (dv.online === true ? 'on' : 'off') + '|'
            + (this.activeDeviceId === dv.deviceId ? 'a' : 'b') + '|'
            // 改名 / 换房间后 key 必须变，否则 ForEach 复用旧节点，界面还是旧名字与旧位置
            + (dv.displayName === undefined ? '' : dv.displayName) + '|'
            + (dv.installLocation === undefined ? '' : dv.installLocation))
        }
        .width('100%')
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)
      }

      this.SensorSectionTitle()
      if (this.sensors.length === 0) {
        this.TipBox('还没有传感器数据。开发板上电并完成一次上报后，这里会自动列出它下面挂的传感器（温湿度、可燃气、光照、人体、门磁、按钮）。', 'off')
      } else {
        Column() {
          ForEach(this.sensors, (s: SensorVo) => {
            Row() {
              Column() {
                Text(s.name === undefined || s.name === '' ? '传感器' : s.name)
                  .fontSize(16)
                  .fontColor(this.th().text1)
                Text((s.location === undefined || s.location === '' ? '未标注位置' : s.location)
                  + ' · ' + (s.lastReading === undefined || s.lastReading === ''
                    ? '还没有数据' : ('最近读数 ' + s.lastReading)))
                  .fontSize(13.5)
                  .fontColor(this.th().text3)
                  .margin({ top: 2 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              // 外部独立传感器：看自己的心跳，板子离线它也可能在线；标出来免得家属以为它接在板子上
              if (s.external === true) {
                Text('外部')
                  .fontSize(11)
                  .fontColor(this.th().text3)
                  .backgroundColor(this.th().surface2)
                  .borderRadius(6)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .margin({ right: 8 })
              }
              this.Badge(s.online === true ? 'safe' : 'off', s.online === true ? '在线' : '离线')
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .alignItems(VerticalAlign.Center)
            .backgroundColor(s.online === true ? '#00000000' : this.th().offSoft)
            .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
          }, (s: SensorVo) => (s.sensorKey === undefined ? '' : s.sensorKey) + '|'
            + (s.online === true ? 'on' : 'off') + '|'
            + (s.lastReading === undefined ? '' : s.lastReading) + '|'
            // 名字和位置也会变（终端换房间时传感器整组跟着搬）：
            // key 里不带它们，ForEach 会复用旧节点，界面继续显示旧位置
            + (s.location === undefined ? '' : s.location) + '|'
            + (s.name === undefined ? '' : s.name))
        }
        .width('100%')
        .borderRadius(14)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)

        // 2026-11-05 起支持外部独立传感器（标「外部」）：它自己联网上报，
        // 在线状态看自己的心跳，开发板离线时它可能仍然在线。所以这句不能再一概而论。
        this.Hint('板载传感器都接在这块开发板上，没有独立联网，开发板离线时会一起离线（终端换位置时它们也跟着搬）；标「外部」的是另买的联网传感器，自己上报，开发板离线也照常工作。')
      }

      if (!this.deviceAddOpen) {
        Text('添加设备')
          .fontSize(16)
          .fontColor(this.th().text1)
          .height(48)
          .width('100%')
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .border({ width: 1, color: this.th().lineStrong })
          .margin({ top: 14 })
          .onClick(() => {
            this.deviceAddOpen = true;
            this.deviceEditId = '';
            this.deviceNewId = '';
            this.deviceName = '';
            this.deviceErr = '';
          })
      }

      if (this.deviceOffline()) {
        this.SectionTitle('排查步骤', '')
        Text('1　看一眼网关的指示灯是否还亮\n2　确认家里的路由器是否正常\n3　把网关断电 10 秒后重新插上\n4　恢复后这里会自动变回「在线」')
          .fontSize(16)
          .lineHeight(31)
          .fontColor(this.th().text1)
          .width('100%')
          .padding(18)
          .borderRadius(14)
          .backgroundColor(this.th().surface)
          .border({ width: 1, color: this.th().line })
        this.TipBox('这段时间发生了什么，我们不知道。设备恢复后，期间的记录会自动补传，不会丢失。', 'off')
      }
      if (this.lowBattery) {
        this.SectionTitle('更换步骤', '')
        Text('1　把按钮从挂绳上取下\n2　拧开后盖，换 CR2032 电池\n3　盖回后盖，按钮上的灯会闪两下\n4　在这里点「已更换」确认')
          .fontSize(16)
          .lineHeight(31)
          .fontColor(this.th().text1)
          .width('100%')
          .padding(18)
          .borderRadius(14)
          .backgroundColor(this.th().surface)
          .border({ width: 1, color: this.th().line })
      }

      this.Hint('单个传感器掉线只会影响那一张指标卡，不会改变整家的安全结论。')
    }
  }

  deviceNeedCount(): number {
    return this.devicesView().filter((d: DevView) => d.state !== 'on').length;
  }

  @Builder DeviceAddForm() {
    Column() {
      Row() {
        Text('添加设备')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .layoutWeight(1)
        Text('取消')
          .fontSize(13.5)
          .fontColor(this.th().brandText)
          .onClick(() => {
            this.deviceAddOpen = false;
            this.deviceErr = '';
          })
      }
      .width('100%')
      .margin({ bottom: 14 })

      Text('设备 ID')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ bottom: 8 })

      TextInput({ text: this.deviceNewId, placeholder: '板子上报的 deviceId（控制台可查）' })
        .height(48)
        .width('100%')
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(15)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .maxLength(62)
        .onChange((v: string) => {
          this.deviceNewId = v;
        })

      Text('设备名称')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ top: 16, bottom: 8 })

      TextInput({ text: this.deviceName, placeholder: '例如：卧室人体感应' })
        .height(48)
        .width('100%')
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(16)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .maxLength(16)
        .onChange((v: string) => {
          this.deviceName = v;
        })

      Text('安装位置')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ top: 16, bottom: 8 })

      Row() {
        ForEach(['客厅', '卧室', '厨房', '卫生间', '随身'], (r: string) => {
          Text(r)
            .fontSize(14)
            .fontColor(this.deviceRoom === r ? this.th().brandText : this.th().text2)
            .fontWeight(this.deviceRoom === r ? FontWeight.Medium : FontWeight.Normal)
            .height(36)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(8)
            .backgroundColor(this.deviceRoom === r ? this.th().surface : '#00000000')
            .onClick(() => {
              this.deviceRoom = r;
            })
        }, (r: string) => r)
      }
      .width('100%')
      .padding(4)
      .borderRadius(10)
      .backgroundColor(this.th().sunken)

      if (this.deviceErr !== '') {
        Text(this.deviceErr)
          .fontSize(14)
          .fontColor(this.th().critStrong)
          .width('100%')
          .margin({ top: 12 })
      }

      Text('确认添加')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .linearGradient({ angle: 180, colors: this.th().gradBrand })
        .margin({ top: 18 })
        .onClick(() => {
          this.addDevice();
        })

      this.Hint('添加后需要设备重新上电并完成一次配对，这里才会出现数据。')
    }
    .width('100%')
    .padding(18)
    .margin({ bottom: 16 })
    .borderRadius(14)
    .backgroundColor(this.th().sunken)
    .border({ width: 1, color: this.th().brandLine })
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 已添加设备的改名 / 换安装位置。
   *
   * 以前设备名和位置只在添加时写一次，之后改不了 —— 板子从客厅挪到卧室，
   * App 里还写着「客厅电视柜」。这里走 PATCH /api/devices/{id}（仅 owner）。
   */
  @Builder DeviceEditForm() {
    Column() {
      Row() {
        Text('修改设备')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .layoutWeight(1)
        Text('取消')
          .fontSize(13.5)
          .fontColor(this.th().brandText)
          .onClick(() => {
            this.deviceEditId = '';
            this.deviceEditErr = '';
          })
      }
      .width('100%')
      .margin({ bottom: 14 })

      Text('设备名称')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ bottom: 8 })

      TextInput({ text: this.deviceEditName, placeholder: '例如：爸妈家' })
        .height(48)
        .width('100%')
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(16)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .maxLength(20)
        .onChange((v: string) => {
          this.deviceEditName = v;
        })

      Text('安装位置')
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ top: 16, bottom: 8 })

      Row() {
        ForEach(['客厅', '卧室', '厨房', '卫生间', '随身'], (r: string) => {
          Text(r)
            .fontSize(14)
            .fontColor(this.deviceEditRoom === r || this.deviceEditRoom.indexOf(r) === 0
              ? this.th().brandText : this.th().text2)
            .fontWeight(this.deviceEditRoom === r || this.deviceEditRoom.indexOf(r) === 0
              ? FontWeight.Medium : FontWeight.Normal)
            .height(36)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(8)
            .backgroundColor(this.deviceEditRoom === r || this.deviceEditRoom.indexOf(r) === 0
              ? this.th().surface : '#00000000')
            .onClick(() => {
              this.deviceEditRoom = r;
            })
        }, (r: string) => r)
      }
      .width('100%')
      .padding(4)
      .borderRadius(10)
      .backgroundColor(this.th().sunken)

      if (this.deviceEditErr !== '') {
        Text(this.deviceEditErr)
          .fontSize(14)
          .fontColor(this.th().critStrong)
          .width('100%')
          .margin({ top: 12 })
      }

      Text(this.deviceEditBusy ? '保存中…' : '保存')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .backgroundColor(this.deviceEditBusy ? this.th().lineStrong : this.th().brandFill)
        .margin({ top: 18 })
        .onClick(() => {
          this.saveDeviceEdit();
        })

      this.Hint('设备名给家里人看，安装位置给上门的人看；改完立即生效。')
    }
    .width('100%')
    .padding(18)
    .margin({ bottom: 16 })
    .borderRadius(14)
    .backgroundColor(this.th().sunken)
    .border({ width: 1, color: this.th().brandLine })
    .alignItems(HorizontalAlign.Start)
  }

  /** 保存改名 / 位置：真调服务端，成功后用返回值重拉，不本地改一份假装成功 */
  saveDeviceEdit(): void {
    if (this.deviceEditBusy || this.deviceEditId === '') {
      return;
    }
    const name: string = this.deviceEditName.trim();
    if (name === '') {
      this.deviceEditErr = '设备名称不能为空';
      return;
    }
    this.deviceEditBusy = true;
    this.deviceEditErr = '';
    const id: string = this.deviceEditId;
    updateDevice(id, name, this.deviceEditRoom).then(() => {
      this.deviceEditBusy = false;
      this.deviceEditId = '';
      this.loadReal();
      this.loadCloud();
    }).catch((e: Object) => {
      this.deviceEditBusy = false;
      const err: Error = e as Error;
      this.deviceEditErr = err.message === undefined || err.message === ''
        ? '保存失败，请稍后重试' : err.message;
    });
  }

  /**
   * 添加设备：**必须真调服务端**。
   *
   * 以前这里只往本地数组 push 一条 `d-<时间戳>`，看着"加上了"，
   * 云端没有这条绑定 —— 之后既收不到告警，也解释不清为什么"设备不存在"。
   * 现在：deviceId 必须是板子真实上报过的，服务端校验通过才建绑定，
   * 失败（DEVICE_NOT_REPORTED / 已被别人绑定）就把原话显示出来。
   */
  addDevice(): void {
    if (this.deviceBusy) {
      return;
    }
    const id: string = this.deviceNewId.trim();
    const name: string = this.deviceName.trim();
    if (id.length < 8) {
      this.deviceErr = '请填写设备 ID（板子上报的 deviceId，至少 8 位）';
      return;
    }
    if (name === '') {
      this.deviceErr = '请填写设备名称';
      return;
    }
    this.deviceBusy = true;
    this.deviceErr = '';
    addDeviceToAccount(id, name, this.deviceRoom).then(() => {
      this.deviceBusy = false;
      this.deviceNewId = '';
      this.deviceName = '';
      this.deviceAddOpen = false;
      // 以服务端为准重新拉：新绑定要出现在列表里，顺便把角色/在线状态一起刷新
      this.loadReal();
      this.loadCloud();
    }).catch((e: Object) => {
      this.deviceBusy = false;
      const err: Error = e as Error;
      this.deviceErr = err.message === undefined || err.message === ''
        ? '添加失败：请确认设备已上电上报过一次' : err.message;
    });
  }

  @Builder DeviceDelConfirm() {
    Column() {
      Text('删除「' + this.deviceDelName() + '」？')
        .fontSize(16.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .width('100%')
      Text('删除后不再接收这台设备的数据，已经产生的历史记录仍然保留。')
        .fontSize(13.5)
        .lineHeight(22)
        .fontColor(this.th().text2)
        .width('100%')
        .margin({ top: 6 })
      Row({ space: 10 }) {
        Text('取消')
          .fontSize(16)
          .fontColor(this.th().text1)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .border({ width: 1, color: this.th().lineStrong })
          .onClick(() => {
            this.deviceDelId = '';
          })
        Text('确认删除')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .linearGradient({ angle: 180, colors: this.th().gradBrand })
          .onClick(() => {
            // 真调服务端逻辑删除（bind_state=REMOVED），不再只从本地数组里抹掉
            const id: string = this.deviceDelId;
            this.deviceDelId = '';
            if (id === '') {
              return;
            }
            removeDevice(id).then(() => {
              this.loadReal();
              this.loadCloud();
            }).catch((e: Object) => {
              const err: Error = e as Error;
              this.getUIContext().getPromptAction().showToast({
                message: err.message === undefined || err.message === '' ? '移除失败，请稍后重试' : err.message,
                duration: 2200
              });
            });
          })
      }
      .width('100%')
      .margin({ top: 16 })
    }
    .width('100%')
    .padding(18)
    .margin({ bottom: 16 })
    .borderRadius(14)
    .backgroundColor(this.th().watchSoft)
    .border({ width: 1, color: this.th().watchLine })
    .alignItems(HorizontalAlign.Start)
  }

  deviceDelName(): string {
    let name: string = '';
    this.devices.forEach((d: DeviceItem) => {
      if (d.id === this.deviceDelId) {
        name = d.name;
      }
    });
    return name;
  }

  /* ============================================================
     隐私与数据
     ============================================================ */
  @Builder PrivacyView() {
    if (this.role !== 'guardian') {
      this.ForbiddenView()
    } else if (this.privacyView === 'collect') {
      this.PrivacyCollect()
    } else if (this.privacyView === 'consent') {
      this.PrivacyConsent()
    } else if (this.privacyView === 'export') {
      this.PrivacyExport()
    } else if (this.privacyView === 'delete') {
      this.PrivacyDelete()
    } else {
      this.PrivacyMain()
    }
  }

  @Builder StatusRow(k: string, v: string, sub: string, tone: string) {
    Row() {
      Text(k)
        .fontSize(15)
        .fontColor(this.th().text2)
        .width(76)
      Column() {
        Text(v)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(tone === 'ok' ? this.th().safeStrong
            : (tone === 'warn' ? this.th().watchStrong
              : (tone === 'crit' ? this.th().critStrong : this.th().text1)))
          .width('100%')
          .textAlign(TextAlign.End)
        if (sub !== '') {
          Text(sub)
            .fontSize(13)
            .fontColor(this.th().text3)
            .width('100%')
            .textAlign(TextAlign.End)
            .margin({ top: 2 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.End)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
    .alignItems(VerticalAlign.Top)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
  }

  @Builder PrivacyMain() {
    this.SectionTitle('现在的状态', '')
    Column() {
      this.StatusRow('采集状态', this.collectItems().length.toString() + ' 项采集中 · 全部生效', '', '')
      this.StatusRow('数据留存', '原始 30 天自动删除', '下次清理 9月15日', '')
      this.StatusRow('可见范围', '3 个角色 · 2 个在线', '', '')
      this.StatusRow('最近访问', '今天 15:40 网格员', '查看过 1 条告警', '')
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.SectionTitle('可以做什么', '')
    Column() {
      this.RowLink('info', '采集什么', '', this.collectItems().length.toString() + ' 项', 'privacy', 'collect')
      this.RowLink('download', '导出数据', '', '约 2.3 MB', 'privacy', 'export')
      this.RowLink('trash', '删除数据', '', '按范围删除', 'privacy', 'delete')
      this.RowLink('lock', '谁能看到', '', '3 个角色', 'matrix', '')
      this.RowLink('chart', '最近访问记录', '', '4 条', 'access', '')
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.Hint('每一行都是此刻的事实，会变化，也能点进去看明细。这里没有一句「我们重视您的隐私」。')
  }

  @Builder PrivacyCollect() {
    this.SectionTitle(this.collectItems().length.toString() + ' 项', '全部逐项可查')
    Column() {
      ForEach(this.collectItems(), (it: CollectItem) => {
        Column() {
          Row() {
            this.RowIcon(it.icon)
            Column() {
              Text(it.name)
                .fontSize(16)
                .fontColor(this.th().text1)
              Text(it.note)
                .fontSize(13.5)
                .fontColor(this.th().text3)
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            this.Badge('safe', '采集中')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.collectOpen = this.collectOpen === it.id ? '' : it.id;
          })

          if (this.collectOpen === it.id) {
            Column() {
              Text('用途')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().text2)
                .width('100%')
              Text(it.use)
                .fontSize(15)
                .lineHeight(25)
                .fontColor(this.th().text2)
                .width('100%')
                .margin({ top: 6 })
              Text('保留期')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().text2)
                .width('100%')
                .margin({ top: 14 })
              Text(it.keep)
                .fontSize(15)
                .lineHeight(25)
                .fontColor(this.th().text2)
                .width('100%')
                .margin({ top: 6 })
              Text('谁能看')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().text2)
                .width('100%')
                .margin({ top: 14 })
              Text(it.who)
                .fontSize(15)
                .lineHeight(25)
                .fontColor(this.th().text2)
                .width('100%')
                .margin({ top: 6 })
              this.TipBox('我们不采集：任何画面、任何声音；也不采集老人的姓名与住址（脱敏为 elder_id）。', 'off')
            }
            .width('100%')
            .padding({ left: 62, right: 16, bottom: 18 })
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      }, (it: CollectItem) => it.id)
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.Hint('点每一项都能看到「用途 / 保留期 / 谁能看」——不是一段声明，是三条可核对的答案。')
  }

  @Builder PrivacyConsent() {
    this.SectionTitle('同意情况', '')
    Column() {
      Row() {
        Column() {
          Text(this.elderName() + '（老人本人）')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
          Text('已同意采集')
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .margin({ top: 6 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        this.Badge('safe', '已确认')
      }
      .width('100%')
      .padding(16)
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })

    Column() {
      Row() {
        Column() {
          Text((this.myName === '' ? '监护人' : this.myName) + '（' + roleOf(this.role).name + '）')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
          Text('已同意采集')
            .fontSize(13.5)
            .fontColor(this.th().text3)
            .margin({ top: 6 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        if (this.consentRevoke) {
          Text('撤回中…')
            .fontSize(14)
            .fontColor(this.th().text3)
        } else {
          Column() {
            this.Badge('safe', '已确认')
            Text('撤回')
              .fontSize(14)
              .fontColor(this.th().critStrong)
              .height(32)
              .margin({ top: 8 })
              .onClick(() => {
                this.consentRevoke = true;
              })
          }
          .alignItems(HorizontalAlign.End)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .margin({ top: 16 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })

    if (this.consentRevoke) {
      Column() {
        Text('撤回后，您将不再收到这个家的告警。')
          .fontSize(14.5)
          .lineHeight(22)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().watchStrong)
          .width('100%')
        Row({ space: 12 }) {
          Text('取消')
            .fontSize(16)
            .fontColor(this.th().text1)
            .height(48)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .onClick(() => {
              this.consentRevoke = false;
            })
          Text('确认撤回')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .height(48)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor(this.th().brandFill)
            .onClick(() => {
              this.consentRevoke = false;
            })
        }
        .width('100%')
        .margin({ top: 12 })
      }
      .width('100%')
      .padding(16)
      .margin({ top: 12 })
      .borderRadius(14)
      .backgroundColor(this.th().watchSoft)
      .border({ width: 1, color: this.th().watchLine })
    }

    this.Hint('老人本人的同意不能由子女代签——这是《个人信息保护法》对敏感个人信息的要求，所以必须由老人在设备上亲手确认。')

    this.SectionTitle('这台设备上确认过什么', '')
    Column() {
      ForEach(['采集活动情况', '采集环境温湿度与燃气', '采集门窗状态', '采集随身按钮的按键'], (t: string) => {
        Row() {
          Text(t)
            .fontSize(15)
            .fontColor(this.th().text1)
            .layoutWeight(1)
          this.Badge('safe', '已同意')
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      }, (t: string) => t)
      Row() {
        Text('不采集任何声音与画面')
          .fontSize(15)
          .fontColor(this.th().text1)
          .layoutWeight(1)
        this.Badge('safe', '始终生效')
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)
  }

  /* ============================================================
     周报 / 月报（服务端 /reports/weekly|monthly）
     ============================================================ */

  loadReport(): void {
    if (this.reportBusy || this.real.deviceId === '') {
      return;
    }
    this.reportBusy = true;
    this.reportErr = '';
    getPeriodReport(this.real.deviceId, this.reportMode, '').then((r: PeriodReportVo) => {
      this.reportBusy = false;
      this.report = r;
    }).catch((e: Error) => {
      this.reportBusy = false;
      this.reportErr = e.message === undefined || e.message === '' ? '周报读取失败' : e.message;
    });
  }

  switchReport(mode: string): void {
    if (this.reportMode === mode) {
      return;
    }
    this.reportMode = mode;
    this.report = null;
    this.loadReport();
  }

  reportRange(): string {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.period === undefined) {
      return '';
    }
    const f: string = r.period.from === undefined ? '' : r.period.from;
    const t: string = r.period.to === undefined ? '' : r.period.to;
    return f === '' ? '' : (f + ' 至 ' + t);
  }

  reportAvg(): string {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.avgActivityPerDay === undefined) {
      return '—';
    }
    return r.avgActivityPerDay.toFixed(1);
  }

  reportTrendText(): string {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.trend === undefined) {
      return '';
    }
    let pctText: string = '';
    if (r.trendPct !== undefined) {
      const p: number = r.trendPct;
      pctText = '（' + (p > 0 ? '+' : '') + Math.round(p * 100).toString() + '%）';
    }
    if (r.trend === 'UP') {
      return '比上一期更活跃' + pctText;
    }
    if (r.trend === 'DOWN') {
      return '比上一期活动减少' + pctText;
    }
    return '与上一期基本持平' + pctText;
  }

  reportTrendKind(): string {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.trend === undefined) {
      return 'off';
    }
    if (r.trend === 'UP') {
      return 'safe';
    }
    if (r.trend === 'DOWN') {
      return 'watch';
    }
    return 'off';
  }

  reportAlertTotal(): number {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.alertCount === undefined || r.alertCount.total === undefined) {
      return 0;
    }
    return r.alertCount.total;
  }

  /** 按固定顺序输出，避免对象 key 顺序导致每次刷新行序乱跳 */
  reportAlertRows(): string[][] {
    const rows: string[][] = [];
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.alertCount === undefined || r.alertCount.byType === undefined) {
      return rows;
    }
    const map: Record<string, number> = r.alertCount.byType;
    const keys: string[] = ['FALL', 'SOS', 'GAS_SMOKE', 'ENV_ABNORMAL',
      'DEVICE_OFFLINE', 'NO_ACTIVITY', 'BASELINE_DRIFT'];
    for (let i = 0; i < keys.length; i++) {
      const k: string = keys[i];
      const v: number = map[k] === undefined ? 0 : map[k];
      if (v > 0) {
        rows.push([this.reportTypeLabel(k), v.toString() + ' 条']);
      }
    }
    return rows;
  }

  reportTypeLabel(k: string): string {
    if (k === 'FALL') { return '跌倒'; }
    if (k === 'SOS') { return '紧急求助'; }
    if (k === 'GAS_SMOKE') { return '烟雾 / 可燃气体'; }
    if (k === 'ENV_ABNORMAL') { return '环境异常'; }
    if (k === 'DEVICE_OFFLINE') { return '设备离线'; }
    if (k === 'NO_ACTIVITY') { return '长时间无活动'; }
    if (k === 'BASELINE_DRIFT') { return '活动量下降'; }
    return '其他异常';
  }

  reportBaselineText(): string {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.baselineCompare === undefined) {
      return '';
    }
    const b = r.baselineCompare;
    const phase: string = b.phase === undefined ? '' : b.phase;
    if (phase === '') {
      return '';
    }
    if (phase === 'WARMUP') {
      return '基线仍在学习期，暂不比较';
    }
    if (b.deltaPct === undefined) {
      return '基线已建立';
    }
    const pct: number = Math.round(b.deltaPct * 100);
    return '较基线 ' + (pct > 0 ? '+' : '') + pct.toString() + '%'
      + (b.drift === true ? '（已标记为明显下降）' : '');
  }

  reportHighlights(): string[] {
    const r: PeriodReportVo | null = this.report;
    if (r === null || r.highlights === undefined) {
      return [];
    }
    return r.highlights;
  }

  /* ============================================================
     设备阈值（温度 / 湿度 / 可燃气）
     ============================================================ */

  /**
   * 读阈值。keepMsg=true 用于保存后的静默刷新 ——
   * 否则「已下发，等待设备确认」这句提示会被刷新清掉，用户以为没成功。
   */
  loadThresholds(keepMsg: boolean = false): void {
    if (this.thrBusy || this.real.deviceId === '') {
      return;
    }
    this.thrBusy = true;
    this.thrErr = '';
    if (!keepMsg) {
      this.thrMsg = '';
    }
    getThresholds(this.real.deviceId).then((vo: ThresholdVo) => {
      this.thrBusy = false;
      this.thr = vo;
      this.thrTemp = this.thrNum(vo.tempHigh);
      this.thrHumi = this.thrNum(vo.humiHigh);
      this.thrGas = this.thrNum(vo.gasHigh);
    }).catch((e: Error) => {
      this.thrBusy = false;
      this.thrErr = e.message === undefined || e.message === '' ? '阈值读取失败' : e.message;
    });
  }

  thrNum(v: number | undefined): string {
    return v === undefined ? '' : v.toFixed(1);
  }

  doSaveThresholds(): void {
    if (this.thrBusy || this.real.deviceId === '') {
      return;
    }
    const t: number = Number.parseFloat(this.thrTemp);
    const h: number = Number.parseFloat(this.thrHumi);
    const g: number = Number.parseFloat(this.thrGas);
    if (Number.isNaN(t) || Number.isNaN(h) || Number.isNaN(g)) {
      this.thrErr = '三项都要填数字（可带一位小数）';
      return;
    }
    if (t < 5 || t > 60) {
      this.thrErr = '温度上限需要在 5 ~ 60 ℃ 之间';
      return;
    }
    if (h < 20 || h > 95) {
      this.thrErr = '湿度上限需要在 20 ~ 95 %RH 之间';
      return;
    }
    if (g < 100 || g > 5000) {
      this.thrErr = '可燃气上限需要在 100 ~ 5000 ppm 之间';
      return;
    }
    this.thrBusy = true;
    this.thrErr = '';
    this.thrMsg = '';
    saveThresholds(this.real.deviceId, t, h, g).then((vo: ThresholdVo) => {
      this.thrBusy = false;
      this.thr = vo;
      this.thrMsg = this.thrStatusText(vo.status);
      // 设备要 1~2 秒才回 threshold_report，稍后再拉一次看「实际生效」
      setTimeout(() => {
        this.loadThresholds(true);
      }, 2500);
    }).catch((e: Error) => {
      this.thrBusy = false;
      this.thrErr = e.message === undefined || e.message === '' ? '保存失败' : e.message;
    });
  }

  thrStatusText(st: string | undefined): string {
    if (st === 'APPLIED') {
      return '设备已确认生效';
    }
    if (st === 'SENT') {
      return '已下发，等待设备确认（设备离线时会延迟）';
    }
    if (st === 'PENDING') {
      return '已保存，正在下发…';
    }
    if (st === 'QUEUED') {
      return '已保存，但下发通道未配置，设备还没收到';
    }
    if (st === 'FAILED') {
      return '下发失败，设备仍按原阈值判定';
    }
    if (st === 'DEFAULT') {
      return '还没有设置过，正在用出厂默认值';
    }
    return '';
  }

  thrAppliedText(): string {
    const v: ThresholdVo | null = this.thr;
    if (v === null || v.appliedTempHigh === undefined) {
      return '设备还没有回报过';
    }
    const h: string = v.appliedHumiHigh === undefined ? '—' : v.appliedHumiHigh.toFixed(1);
    const g: string = v.appliedGasHigh === undefined ? '—' : v.appliedGasHigh.toFixed(0);
    return '温度 ' + v.appliedTempHigh.toFixed(1) + '℃ · 湿度 ' + h + '% · 可燃气 ' + g + ' ppm';
  }

  /* ============================================================
     数据工单：导出 / 删除（POST 202 → 轮询 status）
     ============================================================ */

  doExport(): void {
    if (this.exportBusy || this.real.deviceId === '') {
      return;
    }
    this.exportBusy = true;
    this.exportMsg = '';
    this.exportRequestId = '';
    this.exportStatus = 'PENDING';
    createExport(this.real.deviceId, 'json', '', '').then((r: DataRequestAcceptedVo) => {
      this.exportRequestId = r.requestId === undefined ? '' : r.requestId;
      this.pollExport(0);
    }).catch((e: Error) => {
      this.exportBusy = false;
      this.exportStatus = 'FAILED';
      this.exportMsg = e.message === undefined || e.message === '' ? '导出提交失败' : e.message;
    });
  }

  /** 1.2 秒一次，最多 20 次（约 24 秒）；超过就提示稍后到工单看，不无限轮询 */
  pollExport(tries: number): void {
    if (this.exportRequestId === '') {
      this.exportBusy = false;
      return;
    }
    if (tries > 20) {
      this.exportBusy = false;
      this.exportMsg = '文件还在生成，稍后重新进入本页查看状态';
      return;
    }
    setTimeout(() => {
      getDataRequest(this.exportRequestId).then((r: DataRequestItemVo) => {
        this.exportStatus = r.status === undefined ? '' : r.status;
        if (this.exportStatus === 'DONE') {
          this.exportBusy = false;
          return;
        }
        if (this.exportStatus === 'FAILED') {
          this.exportBusy = false;
          this.exportMsg = '导出失败，请稍后重试';
          return;
        }
        this.pollExport(tries + 1);
      }).catch((e: Error) => {
        this.pollExport(tries + 1);
      });
    }, 1200);
  }

  doDelete(): void {
    if (this.deleteBusy || this.real.deviceId === '' || this.deleteWord !== '删除') {
      return;
    }
    this.deleteBusy = true;
    this.deleteMsg = '';
    this.deleteRequestId = '';
    this.deleteStatus = 'PENDING';
    createDelete(this.real.deviceId, this.deleteFrom.trim(), this.deleteTo.trim())
      .then((r: DataRequestAcceptedVo) => {
        this.deleteRequestId = r.requestId === undefined ? '' : r.requestId;
        this.pollDelete(0);
      }).catch((e: Error) => {
        this.deleteBusy = false;
        this.deleteStatus = 'FAILED';
        this.deleteMsg = e.message === undefined || e.message === '' ? '删除提交失败' : e.message;
      });
  }

  pollDelete(tries: number): void {
    if (this.deleteRequestId === '') {
      this.deleteBusy = false;
      return;
    }
    if (tries > 20) {
      this.deleteBusy = false;
      this.deleteMsg = '删除仍在进行，稍后重新进入本页查看';
      return;
    }
    setTimeout(() => {
      getDataRequest(this.deleteRequestId).then((r: DataRequestItemVo) => {
        this.deleteStatus = r.status === undefined ? '' : r.status;
        if (this.deleteStatus === 'DONE') {
          this.deleteBusy = false;
          this.deleteDone = true;
          // 区间数据已删，重拉一次让统计与简报立刻反映出来
          this.loadReal();
          return;
        }
        if (this.deleteStatus === 'FAILED') {
          this.deleteBusy = false;
          this.deleteMsg = '删除失败，请稍后重试';
          return;
        }
        this.pollDelete(tries + 1);
      }).catch((e: Error) => {
        this.pollDelete(tries + 1);
      });
    }, 1200);
  }

  /** 导出内容的真实条数：本地已加载多少就写多少，不编「1,284 条」这种数 */
  exportRows(): string[][] {
    let cleared: number = 0;
    for (let i = 0; i < this.alerts.length; i++) {
      if (this.alerts[i].state === 'CLEARED') {
        cleared = cleared + 1;
      }
    }
    return [
      ['家庭与设备信息', this.devices.length.toString() + ' 份'],
      ['事件记录', '最近 ' + this.alerts.length.toString() + ' 条'],
      ['每日简报', this.real.briefs.length.toString() + ' 份'],
      ['告警与处置记录', cleared.toString() + ' 条']
    ];
  }

  @Builder PrivacyExport() {
    this.SectionTitle('将导出这个家的', '')
    Column() {
      ForEach(this.exportRows(), (m: string[]) => {
        Row() {
          Text(m[0])
            .fontSize(15)
            .fontColor(this.th().text1)
            .layoutWeight(1)
          Text(m[1])
            .fontSize(15)
            .fontColor(this.th().text2)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      }, (m: string[]) => m[0])
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.SectionTitle('不包含', '')
    Column() {
      ForEach([['原始音频', '从未采集'], ['原始图像', '从未采集'],
        ['老人姓名与住址', '脱敏为 elder_id'], ['家庭成员手机号', '掩码显示']], (m: string[]) => {
        Row() {
          Text('—')
            .fontSize(15)
            .fontColor(this.th().text3)
            .margin({ right: 12 })
          Text(m[0])
            .fontSize(15)
            .fontColor(this.th().text2)
            .layoutWeight(1)
          this.Badge('off', m[1])
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      }, (m: string[]) => m[0])
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.TipBox('「不包含」不是因为导出时剔除了它，而是我们从来就没有。', 'brand')

    this.SectionTitle('格式 · ' + (this.exportFmt === 'csv' ? '约 0.6 MB' : '约 2.3 MB'), '')
    Row({ space: 10 }) {
      Text('JSON')
        .fontSize(14.5)
        .fontWeight(this.exportFmt === 'json' ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.exportFmt === 'json' ? this.th().brandText : this.th().text2)
        .padding({ left: 20, right: 20, top: 9, bottom: 9 })
        .borderRadius(999)
        .backgroundColor(this.exportFmt === 'json' ? this.th().brandSoft : '#00000000')
        .border({
          width: this.exportFmt === 'json' ? 1.5 : 1,
          color: this.exportFmt === 'json' ? this.th().brandFill : this.th().lineStrong
        })
        .onClick(() => {
          this.exportFmt = 'json';
          this.exportDone = false;
        })
      // CSV 暂不做：要处理 24 维数组与 JSON 证据字段的转义，服务端明确回 400。
      // 与其给一个"选了没反应"的按钮，不如置灰并说明。
      Text('CSV（暂不支持）')
        .fontSize(14.5)
        .fontColor(this.th().textDisabled)
        .padding({ left: 20, right: 20, top: 9, bottom: 9 })
        .borderRadius(999)
        .border({ width: 1, color: this.th().lineSubtle })
        .onClick(() => {
          this.exportMsg = '目前只支持 JSON 导出';
        })
    }
    .width('100%')

    Text(this.exportBusy ? '正在打包…' : '导出全部数据')
      .fontSize(16)
      .fontWeight(FontWeight.Medium)
      .fontColor(Color.White)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .linearGradient({ angle: 180, colors: this.th().gradBrand })
      .margin({ top: 20 })
      .opacity(this.exportBusy ? 0.6 : 1)
      .onClick(() => {
        this.doExport();
      })

    if (this.exportStatus === 'PENDING') {
      this.TipBox('已受理（工单 ' + this.exportRequestId + '），正在后台生成 JSON，请稍候…', 'brand')
    } else if (this.exportStatus === 'DONE') {
      this.TipBox('导出完成。文件已生成在服务端 exports/' + this.exportRequestId
        + '.json，可在同一工单下载。', 'brand')
    } else if (this.exportStatus === 'FAILED') {
      this.TipBox(this.exportMsg === '' ? '导出失败，请稍后重试。' : this.exportMsg, 'crit')
    } else if (this.exportMsg !== '') {
      this.TipBox(this.exportMsg, 'watch')
    }
    this.Hint('导出是可验证的：打开文件能看到字段，也能看到「没有音频与图像」——因为从来不采。')
  }

  @Builder PrivacyDelete() {
    this.TipBox('删除后不可恢复，统计数据会一并删除。', 'crit')

    Text('选择范围')
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text2)
      .width('100%')
      .margin({ top: 18, bottom: 10 })

    Row({ space: 12 }) {
      TextInput({ text: this.deleteFrom, placeholder: '2026-09-29' })
        .layoutWeight(1)
        .height(48)
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(15)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .onChange((v: string) => {
          this.deleteFrom = v;
        })
      TextInput({ text: this.deleteTo, placeholder: '2026-10-28' })
        .layoutWeight(1)
        .height(48)
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(15)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .onChange((v: string) => {
          this.deleteTo = v;
        })
    }
    .width('100%')

    this.SectionTitle('将删除', '按所选区间')
    Column() {
      // 与服务端 DELETE /devices/{id}/data 的实际口径一致：
      // 只动采样 / 统计 / 简报；告警与安全日志属于追溯凭证，不删（§8.3）。
      ForEach([['原始采样', '区间内的温湿度 / 气体时序'],
        ['跌倒姿态采样', '区间内的异常时段'],
        ['每日活动统计', this.deleteImpactDays().toString() + ' 天'],
        ['每日简报', this.deleteImpactDays().toString() + ' 份']], (r: string[]) => {
        Row() {
          Text(r[0])
            .fontSize(15)
            .fontColor(this.th().text1)
            .layoutWeight(1)
          Text(r[1])
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      }, (r: string[]) => r[0])
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.SectionTitle('保留', '')
    Text('· 告警记录与处置记录（安全追溯，撤回同意也不删）\n· 安全日志\n· 结束日期之后的全部数据\n· 账号与设备绑定关系')
      .fontSize(15)
      .lineHeight(27)
      .fontColor(this.th().text2)
      .width('100%')
      .padding({ left: 18, right: 18, top: 16, bottom: 16 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })

    Text('请输入「删除」二字以确认')
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text2)
      .width('100%')
      .margin({ top: 18, bottom: 10 })

    TextInput({ text: this.deleteWord, placeholder: '在这里输入：删除' })
      .height(48)
      .width('100%')
      .borderRadius(10)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().lineStrong })
      .fontSize(16)
      .fontColor(this.th().text1)
      .placeholderColor(this.th().text3)
      .onChange((v: string) => {
        this.deleteWord = v;
      })

    Text('输入文字比「再点一次确认」更不容易误触，也比记密码轻。')
      .fontSize(13)
      .lineHeight(20)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 8 })

    Text(this.deleteBusy ? '正在删除…'
      : ('删除这 ' + this.deleteImpactDays().toString() + ' 天数据'))
      .fontSize(17)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.deleteWord === '删除' ? Color.White : this.th().textDisabled)
      .height(52)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .backgroundColor(this.deleteWord === '删除' ? this.th().brandFill : this.th().sunken)
      .opacity(this.deleteBusy ? 0.6 : 1)
      .margin({ top: 20 })
      .onClick(() => {
        this.doDelete();
      })

    this.Hint(this.deleteWord === '删除' ? '　' : '需要先输入「删除」二字，按钮才会生效。')

    if (this.deleteStatus === 'PENDING') {
      this.TipBox('已受理（工单 ' + this.deleteRequestId + '），正在后台删除，请稍候…', 'brand')
    } else if (this.deleteStatus === 'DONE') {
      this.TipBox('删除完成。告警与安全日志按规范保留，可在「最近访问」里看到这次操作留痕。', 'brand')
    } else if (this.deleteStatus === 'FAILED') {
      this.TipBox(this.deleteMsg === '' ? '删除失败，请稍后重试。' : this.deleteMsg, 'crit')
    }
  }

  /* ============================================================
     个人信息
     ============================================================ */
  /** 电话一律完整显示，3-4-4 分组，方便照着念 */
  fmtPhone(p: string): string {
    const d: string = p.replace(new RegExp('[^0-9]', 'g'), '');
    if (d.length !== 11) {
      return p;
    }
    return d.slice(0, 3) + ' ' + d.slice(3, 7) + ' ' + d.slice(7);
  }

  meAddr(): string {
    if (this.role === 'guardian') {
      return this.myAddr;
    }
    if (this.myUnit !== '') {
      return this.myUnit;
    }
    const opts: string[] = roleOf(this.role).addrOptions;
    return opts.length > 0 ? opts[0] : '';
  }

  meAddrLabel(): string {
    return this.role === 'guardian' ? '住址' : roleOf(this.role).addrLabel;
  }

  avatarChar(): string {
    const n: string = this.myName.trim();
    return n === '' ? '我' : n.slice(n.length - 1);
  }

  /** 头像：三种内置样式（演示不做拍照 / 相册） */
  @Builder AvatarDot(size: number) {
    Text(this.avatarChar())
      .fontSize(size * 0.4)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.avatarStyle === 'solid' ? Color.White : this.th().brandText)
      .width(size)
      .height(size)
      .borderRadius(size / 2)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.avatarStyle === 'solid'
        ? this.th().brandFill
        : (this.avatarStyle === 'slate' ? this.th().sunken : this.th().brandSoft))
      .border({
        width: this.avatarStyle === 'slate' ? 1 : 0,
        color: this.th().line
      })
  }

  pfRowValue(edit: string): string {
    if (edit === 'name') {
      return this.myName;
    }
    if (edit === 'phone') {
      return this.fmtPhone(this.myPhone);
    }
    return this.meAddr();
  }

  @Builder ProfileRow(label: string, edit: string) {
    Row() {
      Text(label)
        .fontSize(16)
        .fontColor(this.th().text2)
        .width(76)
      Text(this.pfRowValue(edit))
        .fontSize(16)
        .fontColor(this.th().text1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .textAlign(TextAlign.End)
        .margin({ right: 6 })
      Text('›')
        .fontSize(17)
        .fontColor(this.th().text3)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 15, bottom: 15 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
    .onClick(() => {
      this.openPf(edit);
    })
  }

  @Builder ProfileView() {
    this.SectionTitle('基本信息', '')
    Column() {
      Row() {
        Text('头像')
          .fontSize(16)
          .fontColor(this.th().text2)
          .layoutWeight(1)
        this.AvatarDot(40)
        Text('›')
          .fontSize(17)
          .fontColor(this.th().text3)
          .margin({ left: 6 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)
      .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
      .onClick(() => {
        this.openPf('avatar');
      })

      this.ProfileRow('昵称', 'name')
      this.ProfileRow('手机号', 'phone')
      this.ProfileRow(this.meAddrLabel(), 'address')
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    if (this.role === 'guardian') {
      this.Hint('点头像、昵称、手机号或住址即可修改；这些信息只在共同看护这个家的人之间可见。')
    }
  }

  @Builder ProfileSheet() {
    if (this.pfEdit === 'avatar') {
      this.SheetTitle('更换头像')
      Text('演示原型提供 3 个内置样式，正式版会走拍照或相册。')
        .fontSize(13)
        .lineHeight(20)
        .fontColor(this.th().text3)
        .width('100%')
        .margin({ top: 6, bottom: 14 })
      Row({ space: 10 }) {
        ForEach(['', 'solid', 'slate'], (k: string) => {
          Column() {
            Text(this.avatarChar())
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(k === 'solid' ? Color.White : this.th().brandText)
              .width(48)
              .height(48)
              .borderRadius(24)
              .textAlign(TextAlign.Center)
              .backgroundColor(k === 'solid'
                ? this.th().brandFill
                : (k === 'slate' ? this.th().sunken : this.th().brandSoft))
              .border({
                width: k === 'slate' ? 1 : 0,
                color: this.th().line
              })
            Text(k === '' ? '默认' : (k === 'solid' ? '实心' : '石板'))
              .fontSize(13)
              .fontColor(this.th().text2)
              .margin({ top: 6 })
          }
          .layoutWeight(1)
          .padding({ top: 12, bottom: 12 })
          .borderRadius(12)
          .backgroundColor(this.avatarStyle === k ? this.th().brandSoft : this.th().surface)
          .border({
            width: this.avatarStyle === k ? 1.5 : 1,
            color: this.avatarStyle === k ? this.th().brandFill : this.th().line
          })
          .onClick(() => {
            this.avatarStyle = k;
            this.pfEdit = '';
            this.drawer = '';
          })
        }, (k: string) => k)
      }
      .width('100%')
    } else if (this.pfEdit === 'address' && this.role !== 'guardian') {
      this.SheetTitle('选择' + this.meAddrLabel())
      if (this.pfUnitAdding) {
        Column() {
          TextInput({ text: this.pfUnitDraft,
            placeholder: roleOf(this.role).addrUnit === '网格' ? '例如：幸福社区 · 第五网格'
              : '例如：幸福社区 · 北区物业站' })
            .height(48)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .fontSize(16)
            .fontColor(this.th().text1)
            .placeholderColor(this.th().text3)
            .maxLength(16)
            .margin({ top: 14 })
            .onChange((v: string) => {
              this.pfUnitDraft = v;
              this.pfErr = '';
            })
          if (this.pfErr !== '') {
            Text(this.pfErr)
              .fontSize(14)
              .fontColor(this.th().critStrong)
              .width('100%')
              .margin({ top: 8 })
          } else {
            Text('添加后自动选中；登记过的' + roleOf(this.role).addrUnit + '下次可以直接选。')
              .fontSize(13)
              .lineHeight(20)
              .fontColor(this.th().text3)
              .width('100%')
              .margin({ top: 8 })
          }
          Row({ space: 10 }) {
            Text('取消')
              .fontSize(16)
              .fontColor(this.th().text1)
              .height(48)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .borderRadius(12)
              .border({ width: 1, color: this.th().lineStrong })
              .onClick(() => {
                this.pfUnitAdding = false;
                this.pfErr = '';
              })
            Text('添加')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .height(48)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .borderRadius(12)
              .backgroundColor(this.th().brandFill)
              .onClick(() => {
                this.addPfUnit();
              })
          }
          .width('100%')
          .margin({ top: 14 })
        }
        .width('100%')
      } else {
        Column() {
          ForEach(roleOf(this.role).addrOptions, (o: string) => {
            Row() {
              Text(o)
                .fontSize(16)
                .fontColor(this.th().text1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              if (this.meAddr() === o) {
                Text('✓')
                  .fontSize(15)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.th().brandFill)
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 15, bottom: 15 })
            .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
            .onClick(() => {
              this.myUnit = o;
              this.pfEdit = '';
              this.drawer = '';
            })
          }, (o: string) => o)
          Row() {
            Text('＋ 添加' + roleOf(this.role).addrUnit)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.th().brandFill)
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 15, bottom: 15 })
          .onClick(() => {
            this.pfUnitAdding = true;
            this.pfUnitDraft = '';
            this.pfErr = '';
          })
        }
        .width('100%')
        .margin({ top: 14 })
        .borderRadius(12)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
        .clip(true)
      }
    } else {
      this.SheetTitle('修改' + (this.pfEdit === 'name' ? '昵称'
        : (this.pfEdit === 'phone' ? '手机号'
          : (this.role === 'guardian' ? '住址（含小区）' : '住址'))))
      TextInput({ text: this.pfDraft,
        placeholder: this.pfEdit === 'phone' ? '11 位手机号'
          : (this.pfEdit === 'name' ? '最多 12 个字'
            : (this.role === 'guardian' ? '例如：幸福小区 · 3 号楼 2 单元 501' : '例如：3 号楼 2 单元 501')) })
        .height(48)
        .width('100%')
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(16)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .type(this.pfEdit === 'phone' ? InputType.PhoneNumber : InputType.Normal)
        .maxLength(this.pfEdit === 'phone' ? 11
          : (this.pfEdit === 'name' ? 12 : (this.role === 'guardian' ? 60 : 30)))
        .margin({ top: 14 })
        .onChange((v: string) => {
          this.pfDraft = this.pfEdit === 'phone' ? v.replace(new RegExp('[^0-9]', 'g'), '') : v;
          this.pfErr = '';
        })
      if (this.pfErr !== '') {
        Text(this.pfErr)
          .fontSize(14)
          .fontColor(this.th().critStrong)
          .width('100%')
          .margin({ top: 8 })
      } else {
        this.Hint(this.pfEdit === 'phone'
          ? '用于接收告警与处置通知；正式版换绑需要短信验证码。'
          : (this.pfEdit === 'name' ? '最多 12 个字，家人看到的就是这里。'
            : '写清楚楼栋与门牌，紧急时方便上门。'))
      }
      Row({ space: 10 }) {
        Text('取消')
          .fontSize(16)
          .fontColor(this.th().text1)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(12)
          .border({ width: 1, color: this.th().lineStrong })
          .onClick(() => {
            this.pfEdit = '';
            this.drawer = '';
            this.pfErr = '';
          })
        Text('保存')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .height(48)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .borderRadius(12)
          .backgroundColor(this.th().brandFill)
          .onClick(() => {
            this.savePf();
          })
      }
      .width('100%')
      .margin({ top: 18 })
    }
  }

  openPf(edit: string): void {
    this.pfEdit = edit;
    this.pfErr = '';
    this.pfUnitAdding = false;
    this.pfUnitDraft = '';
    if (edit === 'name') {
      this.pfDraft = this.myName;
    } else if (edit === 'phone') {
      this.pfDraft = this.myPhone;
    } else if (edit === 'address') {
      this.pfDraft = this.meAddr();
    } else {
      this.pfDraft = '';
    }
    this.drawer = 'profile';
  }

  savePf(): void {
    const v: string = this.pfDraft.trim();
    if (this.pfEdit === 'name') {
      if (v === '') {
        this.pfErr = '昵称不能为空';
        return;
      }
      if (v.length > 12) {
        this.pfErr = '昵称最多 12 个字';
        return;
      }
      this.myName = v;
    } else if (this.pfEdit === 'phone') {
      if (!new RegExp('^1[0-9]{10}$').test(v)) {
        this.pfErr = '请填写 11 位手机号，以 1 开头';
        return;
      }
      this.myPhone = v;
    } else if (this.pfEdit === 'address') {
      if (v === '') {
        this.pfErr = '这一项不能为空';
        return;
      }
      if (this.role === 'guardian') {
        if (v.length > 60) {
          this.pfErr = '住址最多 60 个字（小区 + 楼栋门牌）';
          return;
        }
        if (v.indexOf('小区') < 0 && v.indexOf('·') < 0) {
          this.pfErr = '请带上小区名，例如「幸福小区 · 3 号楼 2 单元 501」';
          return;
        }
        if (this.activeDeviceId === '') {
          this.pfErr = '还没有绑定设备，先在「设备」里添加';
          return;
        }
        // 住址必须落到服务端：以前只写内存，换台手机、另一个家属登录就全没了
        const devId: string = this.activeDeviceId;
        updateElder(devId, '', v, '').then(() => {
          this.loadReal();
        }).catch((e: Object) => {
          const err: Error = e as Error;
          this.getUIContext().getPromptAction().showToast({
            message: err.message === undefined || err.message === '' ? '保存失败，请稍后重试' : err.message,
            duration: 2200
          });
        });
        this.myAddr = v;
      } else {
        if (v.length > 30) {
          this.pfErr = '最多 30 个字';
          return;
        }
        this.myUnit = v;
      }
    }
    this.pfErr = '';
    this.pfEdit = '';
    this.drawer = '';
  }

  addPfUnit(): void {
    const nv: string = this.pfUnitDraft.trim();
    if (nv === '') {
      this.pfErr = '请填写' + roleOf(this.role).addrUnit + '名称';
      return;
    }
    const opts: string[] = roleOf(this.role).addrOptions;
    if (opts.indexOf(nv) < 0) {
      opts.push(nv);
    }
    this.myUnit = nv;
    this.pfUnitDraft = '';
    this.pfUnitAdding = false;
    this.pfErr = '';
    this.pfEdit = '';
    this.drawer = '';
  }

  /* ============================================================
     权限矩阵 / 访问记录
     ============================================================ */
  @Builder MatrixView() {
    this.SectionTitle('权限范围', '只读')
    Column() {
      Row() {
        Text('角色').fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.th().text2)
          .layoutWeight(16).padding({ left: 14, top: 12, bottom: 12 })
        Text('状态').fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.th().text2)
          .layoutWeight(7).textAlign(TextAlign.Center)
        Text('告警').fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.th().text2)
          .layoutWeight(12).textAlign(TextAlign.Center)
        Text('明细').fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.th().text2)
          .layoutWeight(6).textAlign(TextAlign.Center)
      }
      .width('100%')
      .backgroundColor(this.th().sunken)

      ForEach(this.matrixRows(), (r: MatrixRow) => {
        Row() {
          Text(r.name)
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
            .layoutWeight(16)
            .padding({ left: 14, top: 12, bottom: 12 })
          Column() {
            Text(r.status)
              .fontSize(14.5)
              .fontColor(r.status === '✓' ? this.th().safeStrong : this.th().text3)
              .fontWeight(FontWeight.Medium)
            if (r.statusNote !== '') {
              Text(r.statusNote).fontSize(11.5).fontColor(this.th().text3)
            }
          }
          .layoutWeight(7)

          Column() {
            Text(r.alert)
              .fontSize(14.5)
              .fontColor(r.alert === '✓' ? this.th().safeStrong : this.th().text3)
              .fontWeight(FontWeight.Medium)
            if (r.alertNote !== '') {
              Text(r.alertNote).fontSize(11.5).fontColor(this.th().watchStrong)
            }
          }
          .layoutWeight(12)

          Text(r.detail)
            .fontSize(14.5)
            .fontColor(r.detail === '✓' ? this.th().safeStrong : this.th().text3)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(6)
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.role === r.key ? this.th().brandSoft : '#00000000')
        .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })
      }, (r: MatrixRow) => r.key)
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)
  }

  @Builder AccessView() {
    this.SectionTitle('最近访问', '4 条')
    Column() {
      ForEach(this.accessLogs(), (l: AccessLog) => {
        Column() {
          Row() {
            Text(l.t).fontSize(13).fontColor(this.th().text3).margin({ right: 8 })
            Text(l.who).fontSize(13).fontColor(this.th().text3)
          }
          .width('100%')
          .margin({ bottom: 3 })

          Text(l.what)
            .fontSize(15)
            .lineHeight(22)
            .fontColor(this.th().text1)
            .width('100%')

          if (l.flag) {
            Text('这次访问已记入审计日志')
              .fontSize(13)
              .fontColor(this.th().off)
              .width('100%')
              .margin({ top: 4 })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .alignItems(HorizontalAlign.Start)
        .backgroundColor(l.flag ? this.th().offSoft : '#00000000')
        .border({
          width: { bottom: 1, left: l.flag ? 3 : 0 },
          color: { bottom: this.th().lineSubtle, left: this.th().offLine }
        })
      }, (l: AccessLog) => l.t + l.what)
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.Hint('只记录「谁看了什么」，不记录任何访问内容。')
    this.TipBox('主动展示一次失败的越权，比展示一百次成功更能说明权限真的在管。', 'off')
  }

  /* ============================================================
     告警详情（ACK 与 CLEAR 永不同屏）
     ============================================================ */
  detailAlert(): AlertItem | null {
    return this.findAlert(this.detailId);
  }

  disposalField(field: string): string {
    const a: AlertItem | null = this.detailAlert();
    if (a === null || a.disposal === null) {
      return '';
    }
    if (field === 'label') {
      return a.disposal.label;
    }
    if (field === 'actual') {
      return a.disposal.actual;
    }
    if (field === 'note') {
      return a.disposal.note;
    }
    return a.disposal.by;
  }

  detailState(): string {
    const a: AlertItem | null = this.detailAlert();
    return a === null ? '' : a.state;
  }

  detailAckLabel(): string {
    if (this.role === 'grid_member') {
      return '我现在就去';
    }
    if (this.role === 'property') {
      return '我已知晓，去现场';
    }
    return '我这就联系';
  }

  timelineNodes(a: AlertItem): TlNode[] {
    const out: TlNode[] = [];
    // 房间只有家属知道；网格员/物业看到的是设备别名，不能编「客厅」
    const where: string = this.role === 'guardian' ? ' · ' + typeOf(a.type).room : '';
    out.push(new TlNode('触发告警', fmtClock(a.ts) + where, 'crit'));

    /*
     * 通知对象只能来自真实成员列表（owner 才拉得到）。
     * 以前这里写死「已通知 2 位家人 · 张伟（子女）· 王秀英（网格员）」，
     * 换个账号登录就变成假信息；现在拉不到就只说「已通知家属」。
     */
    let notified: string = '已通知家属';
    let who: string = '';
    if (this.members.length > 0) {
      notified = '已通知 ' + this.members.length.toString() + ' 位成员';
      const names: string[] = [];
      for (let i = 0; i < this.members.length; i++) {
        const n: string = this.members[i].nickname || '';
        if (n !== '') {
          names.push(n + '（' + this.memberRoleLabel(this.members[i].role || '') + '）');
        }
      }
      who = names.join(' · ');
    }
    out.push(new TlNode(notified, fmtClock(a.ts + 60000) + (who === '' ? '' : ' · ' + who), 'brand'));

    if (a.ackedAt > 0) {
      // 确认人就是当前账号：用服务端下发的昵称，不再写死「张伟」
      const me: string = this.myName === '' ? '我' : this.myName;
      out.push(new TlNode(me + ' 已确认，正在处置', fmtClock(a.ackedAt), 'brand'));
    }
    if (a.state === 'CLEARED' && a.clearedAt > 0) {
      const isFalse: boolean = a.disposal !== null && a.disposal.code === 'false';
      out.push(new TlNode(isFalse ? '记为误报 · 已用于优化判定'
        : '处置完成 · ' + (a.disposal !== null ? a.disposal.label : ''),
        fmtClock(a.clearedAt) + (a.disposal !== null && a.disposal.actual !== ''
          ? ' · ' + a.disposal.actual : ''), isFalse ? 'ghost' : 'safe'));
    } else if (a.state === 'ACKED') {
      out.push(new TlNode(this.role === 'guardian' ? '等待填写处置结果' : '等家属填写处置结果',
        this.role === 'guardian' ? '提交后归档' : '处置权在监护人', 'ghost', true));
    }
    return out;
  }

  /**
   * 时间线。
   * 踩过的坑：竖线用 layoutWeight / height('100%') 画时，在 Scroll 里没有确定高度，
   * 会被解析成「能占多少占多少」→ 整块被拉到一屏高，几条记录之间相隔几百像素。
   * 现在全部用固定数字（文字行高也固定），高度完全可预测：
   *   一条记录 = 标题 20 + 2 + 副标题 17 = 39，加行间距 10 → 49
   *   圆点 9 从 y=5 开始，竖线从 y=17 画到 y=49，正好接上下一个圆点
   */
  @Builder Timeline(a: AlertItem) {
    this.SectionTitle('时间线', this.timelineNodes(a).length.toString() + ' 条')
    Column() {
      ForEach(this.timelineNodes(a), (n: TlNode, idx: number) => {
        Row() {
          Column() {
            Row()
              .width(9)
              .height(9)
              .borderRadius(4.5)
              .margin({ top: 5 })
              .backgroundColor(this.tlDotColor(n.kind))
              .border({
                width: n.kind === 'ghost' ? 1.5 : 0,
                color: this.th().text3
              })
            if (idx < this.timelineNodes(a).length - 1) {
              Row()
                .width(2)
                .height(32)
                .backgroundColor(this.th().lineSubtle)
                .margin({ top: 3 })
            }
          }
          .width(18)
          .alignItems(HorizontalAlign.Center)

          Column() {
            Text(n.title)
              .fontSize(15)
              .lineHeight(20)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor(this.th().text1)
              .width('100%')
            Text(n.sub)
              .fontSize(12.5)
              .lineHeight(17)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor(this.th().text3)
              .width('100%')
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 8, bottom: idx < this.timelineNodes(a).length - 1 ? 10 : 0 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
        .opacity(n.future ? 0.55 : 1)
      }, (n: TlNode) => n.title)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  tlDotColor(kind: string): string {
    if (kind === 'crit') {
      return this.th().crit;
    }
    if (kind === 'brand') {
      return this.th().brandFill;
    }
    if (kind === 'safe') {
      return this.th().safeFill;
    }
    return '#00000000';
  }

  actualOptions(): string[] {
    return ['家里来了客人 / 临时有人', '只是有声响（关门、东西掉落）', '老人正在睡觉 / 休息',
      '设备摆放位置不合适', '其他（需填写，20 字以内）'];
  }

  /** 选择行：四个变体各读各的状态（@Builder 参数按值传递，状态当参数传不会刷新） */
  @Builder NotifyOpt(key: string, label: string) {
    Row() {
      Row()
        .width(20)
        .height(20)
        .borderRadius(10)
        .border({
          width: this.notifyOn(key) ? 5.5 : 1.5,
          color: this.notifyOn(key) ? this.th().brandFill : this.th().lineStrong
        })
        .margin({ right: 12 })
      Text(label)
        .fontSize(16)
        .lineHeight(23)
        .fontColor(this.th().text1)
        .fontWeight(this.notifyOn(key) ? FontWeight.Medium : FontWeight.Normal)
        .layoutWeight(1)
      if (this.notifyOn(key)) {
        Text('✓')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th().brandFill)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .margin({ bottom: 12 })
    .borderRadius(10)
    .backgroundColor(this.notifyOn(key) ? this.th().brandSoft : this.th().surface)
    .border({
      width: this.notifyOn(key) ? 1.5 : 1,
      color: this.notifyOn(key) ? this.th().brandFill : this.th().line
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.toggleNotify(key);
    })
  }

  @Builder ThemeOpt(mode: string, label: string) {
    Row() {
      Row()
        .width(20)
        .height(20)
        .borderRadius(10)
        .border({
          width: this.themeMode === mode ? 5.5 : 1.5,
          color: this.themeMode === mode ? this.th().brandFill : this.th().lineStrong
        })
        .margin({ right: 12 })
      Text(label)
        .fontSize(16)
        .lineHeight(23)
        .fontColor(this.th().text1)
        .fontWeight(this.themeMode === mode ? FontWeight.Medium : FontWeight.Normal)
        .layoutWeight(1)
      if (this.themeMode === mode) {
        Text('✓')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th().brandFill)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .margin({ bottom: 12 })
    .borderRadius(10)
    .backgroundColor(this.themeMode === mode ? this.th().brandSoft : this.th().surface)
    .border({
      width: this.themeMode === mode ? 1.5 : 1,
      color: this.themeMode === mode ? this.th().brandFill : this.th().line
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.themeMode = mode;
    })
  }

  @Builder DisposalOpt(o: OptionItem) {
    Row() {
      Row()
        .width(20)
        .height(20)
        .borderRadius(10)
        .border({
          width: this.formCode === o.code ? 5.5 : 1.5,
          color: this.formCode === o.code ? this.th().brandFill : this.th().lineStrong
        })
        .margin({ right: 12 })
      Text(o.label)
        .fontSize(16)
        .lineHeight(23)
        .fontColor(this.th().text1)
        .fontWeight(this.formCode === o.code ? FontWeight.Medium : FontWeight.Normal)
        .layoutWeight(1)
      if (this.formCode === o.code) {
        Text('✓')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th().brandFill)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .margin({ bottom: 12 })
    .borderRadius(10)
    .backgroundColor(this.formCode === o.code ? this.th().brandSoft : this.th().surface)
    .border({
      width: this.formCode === o.code ? 1.5 : 1,
      color: this.formCode === o.code ? this.th().brandFill : this.th().line
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.formCode = o.code;
    })
  }

  @Builder ActualOpt(x: string) {
    Row() {
      Row()
        .width(20)
        .height(20)
        .borderRadius(10)
        .border({
          width: this.formActual === x ? 5.5 : 1.5,
          color: this.formActual === x ? this.th().brandFill : this.th().lineStrong
        })
        .margin({ right: 12 })
      Text(x)
        .fontSize(16)
        .lineHeight(23)
        .fontColor(this.th().text1)
        .fontWeight(this.formActual === x ? FontWeight.Medium : FontWeight.Normal)
        .layoutWeight(1)
      if (this.formActual === x) {
        Text('✓')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.th().brandFill)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .margin({ bottom: 12 })
    .borderRadius(10)
    .backgroundColor(this.formActual === x ? this.th().brandSoft : this.th().surface)
    .border({
      width: this.formActual === x ? 1.5 : 1,
      color: this.formActual === x ? this.th().brandFill : this.th().line
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.formActual = x;
    })
  }

  @Builder DisposalForm(a: AlertItem) {
    this.SectionTitle('处置结果',
      this.role === 'guardian'
        ? this.disposalOptions().length.toString() + ' 项'
        : '精简 ' + this.disposalOptions().length.toString() + ' 项')
    ForEach(this.disposalOptions(), (o: OptionItem) => {
      this.DisposalOpt(o)
    }, (o: OptionItem) => o.code)

    if (this.formCode === 'false') {
      this.TipBox('记为误报后，这条判定会用于优化后续的识别标准。它在时间线上会显示为一个空心灰点，不会标红。', 'brand')
      Text() {
        Span('实际情况 ').fontSize(15).fontColor(this.th().text2)
        Span('必选').fontSize(15).fontWeight(FontWeight.Medium).fontColor(this.th().critStrong)
      }
      .width('100%')
      .margin({ top: 18, bottom: 10 })
      ForEach(this.actualOptions(), (x: string) => {
        this.ActualOpt(x)
      }, (x: string) => x)
    }

    Text('备注（选填）')
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text2)
      .width('100%')
      .margin({ top: 18, bottom: 10 })

    TextArea({ text: this.formNote, placeholder: '补充说明（选填，最多 200 字）' })
      .height(96)
      .width('100%')
      .borderRadius(10)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().lineStrong })
      .fontSize(17)
      .fontColor(this.th().text1)
      .placeholderColor(this.th().text3)
      .maxLength(200)
      .onChange((v: string) => {
        this.formNote = v;
      })

    Text(this.formNote.length.toString() + '/200')
      .fontSize(13)
      .fontColor(this.th().text3)
      .width('100%')
      .textAlign(TextAlign.End)
      .margin({ top: 4 })

    this.Hint('提交后这条告警会归档到「已闭环」，随时可以更正处置结果。')
  }

  @Builder DetailView() {
    if (this.detailAlert() === null) {
      this.Empty('info', '这条告警已经不在了。', '可能已被其他家人处理，或者老人已在设备上取消。', '')
      Text('返回列表')
        .fontSize(16)
        .fontColor(this.th().text1)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(12)
        .border({ width: 1, color: this.th().lineStrong })
        .margin({ top: 4 })
        .onClick(() => {
          this.backToAlerts();
        })
    } else if (this.detailAlert() !== null) {
      this.AlertCard(this.detailAlert() as AlertItem, false)
      Row().height(6)

      // 处置表单只给监护人；网格员 / 物业看到的是时间线（他们的动作是「我这就联系」）
      if ((this.detailState() === 'ACKED' || this.correctMode) && this.role === 'guardian') {
        // 待填结果时，「要做什么」排在最前面：时间线是经过，不该挡着表单
        this.DisposalForm(this.detailAlert() as AlertItem)
        Row()
          .width('100%')
          .height(1)
          .backgroundColor(this.th().lineSubtle)
          .margin({ top: 20, bottom: 18 })
        this.Timeline(this.detailAlert() as AlertItem)
      } else {
        this.Timeline(this.detailAlert() as AlertItem)

        if (this.detailState() !== 'CLEARED' && this.detailState() !== 'ACKED') {
          this.RoleInfo(this.detailAlert() as AlertItem)
        } else if (this.detailState() === 'CLEARED') {
          this.SectionTitle('处置记录', '')
          Column() {
            this.DetailRow('处置结果', this.disposalField('label'))
            if (this.disposalField('actual') !== '') {
              this.DetailRow('实际情况', this.disposalField('actual'))
            }
            if (this.disposalField('note') !== '') {
              this.DetailRow('备注', this.disposalField('note'))
            }
            this.DetailRow('记录人', this.disposalField('by'))
          }
          .width('100%')
          .borderRadius(14)
          .backgroundColor(this.th().surface)
          .border({ width: 1, color: this.th().line })
          .clip(true)

          if (!this.correctMode) {
            Text('更正处置结果')
              .fontSize(16)
              .fontColor(this.th().brandText)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 18 })
              .onClick(() => {
                this.correctMode = true;
              })
          }
        }
      }
    }
  }

  @Builder RoleInfo(a: AlertItem) {
    if (this.role === 'guardian') {
      this.SectionTitle('现在可以做的', '')
      Column() {
        Row() {
          Text('1').fontSize(16).fontColor(this.th().text3).width(16).margin({ right: 10 })
          Text('打电话给李奶奶，确认情况').fontSize(16).lineHeight(26).fontColor(this.th().text1)
            .layoutWeight(1)
          Text('拨打')
            .fontSize(14)
            .fontColor(this.th().brandText)
            .onClick(() => {
              this.calling = true;
            })
        }
        .width('100%')
        .margin({ bottom: 10 })
        .alignItems(VerticalAlign.Center)
        Row() {
          Text('2').fontSize(16).fontColor(this.th().text3).width(16).margin({ right: 10 })
          Text('联系不上时，请网格员上门查看').fontSize(16).lineHeight(26).fontColor(this.th().text1)
        }
        .width('100%')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 18, bottom: 18 })
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .alignItems(HorizontalAlign.Start)
    } else {
      this.SectionTitle('现场需要的信息', '')
      Column() {
        if (this.role === 'grid_member') {
          this.DetailRow('地址', this.elderAddr())
          this.DetailRow('联系人', this.elderName()
            + (this.real.elderPhone === '' ? '' : ' · ' + this.fmtPhone(this.real.elderPhone)))
          this.DetailRow('家属', this.myName + ' · ' + this.fmtPhone(this.myPhone))
        } else {
          this.DetailRow('位置', this.elderAddr() + ' · ' + a.room)
          this.DetailRow('时间', fmtRel(a.ts))
          this.DetailRow('类型', this.alertTitle(a))
        }
      }
      .width('100%')
      .borderRadius(14)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().line })
      .clip(true)
    }
  }

  /* ============================================================
     归档结果
     ============================================================ */
  @Builder ResultView() {
    Column() {
      Row() {
        AppIcon({ name: 'check', iconSize: 28, color: this.th().safeStrong, sw: 2 })
      }
      .width(64)
      .height(64)
      .borderRadius(32)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.th().safeSoft)
      .border({ width: 1, color: this.th().safeLine })
      .margin({ bottom: 22 })

      Text('已经记下了')
        .fontSize(28)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)

      Text('这条告警已归档到「已闭环」。家里现在：' + this.heroData().concl + '。')
        .fontSize(16)
        .lineHeight(26)
        .fontColor(this.th().text2)
        .textAlign(TextAlign.Center)
        .margin({ top: 12 })
    }
    .width('100%')
    .padding({ top: 56 })
    .alignItems(HorizontalAlign.Center)

    Column() {
      this.DetailRow('处置结果', this.resultLabel())
      if (this.resultActual() !== '') {
        this.DetailRow('实际情况', this.resultActual())
      }
      this.DetailRow('用时', this.resultMinutes().toString() + ' 分钟')
    }
    .width('100%')
    .margin({ top: 32 })
    .borderRadius(14)
    .backgroundColor(this.th().surface)
    .border({ width: 1, color: this.th().line })
    .clip(true)

    this.Hint('1.5 秒后自动回到预警列表')
  }

  resultAlert(): AlertItem | null {
    return this.findAlert(this.resultId);
  }

  resultLabel(): string {
    const a: AlertItem | null = this.resultAlert();
    if (a === null || a.disposal === null) {
      return '';
    }
    return a.disposal.label;
  }

  resultActual(): string {
    const a: AlertItem | null = this.resultAlert();
    if (a === null || a.disposal === null) {
      return '';
    }
    return a.disposal.actual;
  }

  resultMinutes(): number {
    const a: AlertItem | null = this.resultAlert();
    if (a === null) {
      return 1;
    }
    return Math.max(1, Math.round((a.clearedAt - a.ts) / MIN));
  }

  /* ============================================================
     无权限（不是错误页，是信息页）
     ============================================================ */
  @Builder ForbiddenView() {
    Column() {
      Row() {
        AppIcon({ name: 'shield', iconSize: 22, color: this.th().off, sw: 1.7 })
      }
      .width(44)
      .height(44)
      .borderRadius(12)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.th().offSoft)
      .margin({ bottom: 18 })

      Text('这项内容不归您查看')
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)

      Text(this.roleLine())
        .fontSize(16)
        .lineHeight(26)
        .fontColor(this.th().text2)
        .textAlign(TextAlign.Center)
        .margin({ top: 8 })

      // 号码一律读服务端账号信息，不再写死演示号；没登录/没填就说清楚
      Text('如果需要，请联系 ' + (this.myName === '' ? '家人' : this.myName) + '（家属）\n'
        + (this.myPhone === '' ? '未登记电话' : this.fmtPhone(this.myPhone)))
        .fontSize(16)
        .lineHeight(27)
        .fontColor(this.th().text1)
        .textAlign(TextAlign.Center)
        .margin({ top: 22 })

      Text('返 回')
        .fontSize(16)
        .fontColor(this.th().text1)
        .height(48)
        .width(200)
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .margin({ top: 26 })
        .onClick(() => {
          this.back();
        })
    }
    .width('100%')
    .padding({ top: 80, bottom: 80 })
    .alignItems(HorizontalAlign.Center)
  }

  /* ============================================================
     登录 / 注册
     ============================================================ */
  @Builder LoginView() {
    Column() {
      // 品牌徽标：直接用 logo 裁出的深蓝方块（含白描线 + 红飘带），比原来的占位图标更能立住品牌
      Image($r('app.media.logo_badge'))
        .width(68)
        .height(68)
        .borderRadius(19)
        .objectFit(ImageFit.Cover)
        .shadow({ radius: 18, color: '#330B1220', offsetX: 0, offsetY: 8 })
        .margin({ bottom: 16 })

      Text('安居鹤')
        .fontSize(26)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .width('100%')

      Text(this.loginMode === 'register' ? '注册一个新账号，并选择您在这个家的身份' : '登录后才能查看这个家的状态')
        .fontSize(14.5)
        .lineHeight(23)
        .fontColor(this.th().text3)
        .width('100%')
        .margin({ top: 6 })
    }
    .width('100%')
    .padding({ top: 34, bottom: 6 })
    .alignItems(HorizontalAlign.Start)

    Row() {
      this.LoginSeg('登录', 'login')
      this.LoginSeg('注册', 'register')
    }
    .width('100%')
    .padding(4)
    .borderRadius(10)
    .backgroundColor(this.th().sunken)
    .margin({ top: 24, bottom: 4 })

    if (this.loginMode === 'register') {
      this.LoginLabel('您的称呼')
      TextInput({ text: this.loginName, placeholder: '例如：张伟' })
        .height(48)
        .width('100%')
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(16)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .maxLength(12)
        .onChange((v: string) => {
          this.loginName = v;
        })

      this.LoginLabel('您的身份')
      Row({ space: 8 }) {
        this.IdentityChip('guardian', '家属')
        this.IdentityChip('grid_member', '社区网格员')
        this.IdentityChip('property', '物业值班')
      }
      .width('100%')

      this.RegisterIdentityBlock()
    }

    this.LoginLabel('手机号')
    TextInput({ text: this.loginPhone, placeholder: '11 位手机号' })
      .height(48)
      .width('100%')
      .type(InputType.PhoneNumber)
      .borderRadius(10)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().lineStrong })
      .fontSize(16)
      .fontColor(this.th().text1)
      .placeholderColor(this.th().text3)
      .maxLength(11)
      .onChange((v: string) => {
        this.loginPhone = v;
      })

    this.LoginLabel('验证码')
    Row({ space: 10 }) {
      TextInput({ text: this.loginCode, placeholder: '6 位验证码' })
        .layoutWeight(1)
        .height(48)
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().lineStrong })
        .fontSize(16)
        .fontColor(this.th().text1)
        .placeholderColor(this.th().text3)
        .maxLength(6)
        .onChange((v: string) => {
          this.loginCode = v;
        })
      Text(this.codeWait > 0 ? this.codeWait.toString() + ' 秒后重发' : '获取验证码')
        .fontSize(15)
        .fontColor(this.codeWait > 0 ? this.th().textDisabled : this.th().text1)
        .height(48)
        .padding({ left: 14, right: 14 })
        .textAlign(TextAlign.Center)
        .borderRadius(12)
        .border({ width: 1, color: this.th().lineStrong })
        .onClick(() => {
          if (this.codeWait === 0 && !this.loginBusy) {
            this.sendCode().catch(() => {
            });
          }
        })
    }
    .width('100%')

    if (this.codeSent) {
      this.Hint('验证码已发送，演示环境固定为 123456，5 分钟内有效（同一手机号 60 秒只能发一次）。')
    }

    if (this.loginErr !== '') {
      Text(this.loginErr)
        .fontSize(14)
        .lineHeight(22)
        .fontColor(this.th().critStrong)
        .width('100%')
        .margin({ top: 12 })
    }

    Text(this.loginMode === 'register' ? '注册并登录' : '登录')
      .fontSize(17)
      .fontWeight(FontWeight.Medium)
      .fontColor(Color.White)
      .height(52)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .linearGradient({ angle: 180, colors: this.th().gradBrand })
      .margin({ top: 24 })
      .onClick(() => {
        this.doLogin().catch(() => {
        });
      })
  }

  @Builder LoginLabel(text: string) {
    Text(text)
      .fontSize(13.5)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text2)
      .width('100%')
      .margin({ top: 18, bottom: 8 })
  }

  /** 注册页身份：一行三选一。选中 = 品牌描边 + 柔底 + 实心点 */
  @Builder IdentityChip(code: string, label: string) {
    Row() {
      Row() {
        if (this.loginRole === code) {
          Row()
            .width(7)
            .height(7)
            .borderRadius(3.5)
            .backgroundColor(Color.White)
        }
      }
      .width(16)
      .height(16)
      .borderRadius(8)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.loginRole === code ? this.th().brandFill : '#00000000')
      .border({
        width: this.loginRole === code ? 0 : 1.5,
        color: this.th().lineStrong
      })
      .margin({ right: 6 })

      Text(label)
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 6, right: 6, top: 12, bottom: 12 })
    .borderRadius(10)
    .backgroundColor(this.loginRole === code ? this.th().brandSoft : this.th().surface)
    .border({
      width: this.loginRole === code ? 1.5 : 1,
      color: this.loginRole === code ? this.th().brandFill : this.th().line
    })
    .onClick(() => {
      this.setRegisterRole(code);
    })
  }

  /**
   * 注册第三步：不同身份要的东西不同 —— 选中身份后在下面展开，
   * 而不是把所有人的字段都堆在一张表上。
   */
  @Builder RegisterIdentityBlock() {
    if (this.loginRole !== '') {
      Column() {
        Column() {
          Text(this.loginRole === 'guardian' ? '绑定这台设备' : ('选择您所属的' + this.unitWord()))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.th().text1)
            .width('100%')
          Text(this.loginRole === 'guardian'
            ? '要知道家里的状态，得先认设备。'
            : '注册只是登记意向：身份要由设备主人（家属）邀请、您接受之后才生效。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor(this.th().text3)
            .width('100%')
            .margin({ top: 4 })
        }
        .width('100%')
        .padding({ top: 16 })
        .border({ width: { top: 1 }, color: { top: this.th().lineSubtle } })

        if (this.loginRole === 'guardian') {
          this.LoginLabel('设备 ID')
          TextInput({ text: this.loginDevId, placeholder: '请输入设备id' })
            .height(48)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .fontSize(16)
            .fontColor(this.th().text1)
            .placeholderColor(this.th().text3)
            .maxLength(20)
            .onChange((v: string) => {
              // SN 只有大写字母、数字和短横
              this.loginDevId = v.toUpperCase().replace(new RegExp('[^A-Z0-9-]', 'g'), '');
              this.loginErr = '';
            })

          // 住址拆成「小区 + 楼栋门牌」：只让填门牌，网格员/物业上门时进不了小区
          this.LoginLabel('所在小区')
          TextInput({ text: this.loginCommunity, placeholder: '例如：幸福小区 / 阳光花园 3 期' })
            .height(48)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .fontSize(16)
            .fontColor(this.th().text1)
            .placeholderColor(this.th().text3)
            .maxLength(20)
            .onChange((v: string) => {
              this.loginCommunity = v;
              this.loginErr = '';
            })

          this.LoginLabel('楼栋门牌')
          TextInput({ text: this.loginAddr, placeholder: '例如：3 号楼 2 单元 501' })
            .height(48)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .fontSize(16)
            .fontColor(this.th().text1)
            .placeholderColor(this.th().text3)
            .maxLength(30)
            .onChange((v: string) => {
              this.loginAddr = v;
              this.loginErr = '';
            })
          this.Hint('保存为「小区 · 楼栋门牌」；紧急时上门的人靠这两段才能找对地方。')
        } else {
          this.LoginLabel(this.unitWord())
          this.UnitPicker()
        }
      }
      .width('100%')
    }
  }

  /** 所属网格 / 所属单位：点开列表选，或当场新增一个 */
  @Builder UnitPicker() {
    Column() {
      Row() {
        Text(this.loginUnit !== '' ? this.loginUnit : ('请选择您所属的' + this.unitWord()))
          .fontSize(16)
          .fontColor(this.loginUnit !== '' ? this.th().text1 : this.th().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('›')
          .fontSize(18)
          .fontColor(this.th().text3)
      }
      .width('100%')
      .height(48)
      .padding({ left: 14, right: 14 })
      .borderRadius(10)
      .backgroundColor(this.th().surface)
      .border({ width: 1, color: this.th().lineStrong })
      .onClick(() => {
        this.unitOpen = !this.unitOpen;
        this.unitAdding = false;
        this.unitErr = '';
        this.loginErr = '';
      })

      if (this.unitOpen) {
        Column() {
          if (this.unitAdding) {
            Column() {
              TextInput({ text: this.unitDraft, placeholder: this.unitPlaceholder() })
                .height(48)
                .width('100%')
                .borderRadius(10)
                .backgroundColor(this.th().surface)
                .border({ width: 1, color: this.th().lineStrong })
                .fontSize(16)
                .fontColor(this.th().text1)
                .placeholderColor(this.th().text3)
                .maxLength(16)
                .onChange((v: string) => {
                  this.unitDraft = v;
                  this.unitErr = '';
                })
              if (this.unitErr !== '') {
                Text(this.unitErr)
                  .fontSize(14)
                  .fontColor(this.th().critStrong)
                  .width('100%')
                  .margin({ top: 8 })
              }
              Row({ space: 8 }) {
                Text('取消')
                  .fontSize(15)
                  .fontColor(this.th().text1)
                  .height(44)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Center)
                  .borderRadius(10)
                  .border({ width: 1, color: this.th().lineStrong })
                  .onClick(() => {
                    this.unitAdding = false;
                    this.unitErr = '';
                  })
                Text('添加')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.th().brandFill)
                  .height(44)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Center)
                  .borderRadius(10)
                  .border({ width: 1, color: this.th().brandFill })
                  .onClick(() => {
                    this.saveUnit();
                  })
              }
              .width('100%')
              .margin({ top: 12 })
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 12, bottom: 12 })
          } else {
            ForEach(this.unitOptions, (o: string) => {
              Row() {
                Text(o)
                  .fontSize(15.5)
                  .fontColor(this.th().text1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                if (this.loginUnit === o) {
                  Text('✓')
                    .fontSize(15)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(this.th().brandFill)
                }
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 14, bottom: 14 })
              .border({ width: { bottom: 1 }, color: { bottom: this.th().lineSubtle } })
              .onClick(() => {
                this.loginUnit = o;
                this.unitOpen = false;
                this.loginErr = '';
              })
            }, (o: string) => o)

            Row() {
              Text('＋ 添加' + this.unitWord())
                .fontSize(15.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.th().brandFill)
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 14, bottom: 14 })
            .onClick(() => {
              this.unitAdding = true;
              this.unitDraft = '';
              this.unitErr = '';
            })
          }
        }
        .width('100%')
        .margin({ top: 8 })
        .borderRadius(10)
        .backgroundColor(this.th().surface)
        .border({ width: 1, color: this.th().line })
      }
    }
    .width('100%')
  }

  /** 「网格」还是「单位」 */
  unitWord(): string {
    if (this.loginRole === '') {
      return '单位';
    }
    return roleOf(this.loginRole).addrUnit;
  }

  unitPlaceholder(): string {
    return this.unitWord() === '网格' ? '例如：幸福社区 · 第五网格' : '例如：幸福社区 · 北区物业站';
  }

  setRegisterRole(code: string): void {
    this.loginRole = code;
    this.loginErr = '';
    this.unitOpen = false;
    this.unitAdding = false;
    this.unitErr = '';
    this.loginUnit = '';
    this.unitOptions = roleOf(code).addrOptions.slice();
  }

  saveUnit(): void {
    const nv: string = this.unitDraft.trim();
    if (nv === '') {
      this.unitErr = '请填写' + this.unitWord() + '名称';
      return;
    }
    const list: string[] = this.unitOptions.slice();
    if (list.indexOf(nv) < 0) {
      list.push(nv);
    }
    this.unitOptions = list;
    // 写回角色表：个人信息那边读的是同一份
    const opts: string[] = roleOf(this.loginRole).addrOptions;
    if (opts.indexOf(nv) < 0) {
      opts.push(nv);
    }
    this.loginUnit = nv;
    this.unitDraft = '';
    this.unitErr = '';
    this.unitAdding = false;
    this.unitOpen = false;
  }

  /**
   * 发验证码 —— 真的调服务端。
   * 以前这里只把 `codeSent` 置 true，页面装作"已发送"，其实一条短信都没发、库里也没有码。
   */
  async sendCode(): Promise<void> {
    const re: RegExp = new RegExp('^1[0-9]{10}$');
    if (!re.test(this.loginPhone)) {
      this.loginErr = '请先填写 11 位手机号';
      return;
    }
    this.loginErr = '';
    this.loginBusy = true;
    try {
      await requestCode(this.loginPhone.trim());
      this.codeSent = true;
      this.codeWait = 60;
    } catch (e) {
      const err: Error = e as Error;
      this.loginErr = err.message === undefined ? '验证码发送失败' : err.message;
    }
    this.loginBusy = false;
  }

  /**
   * 登录 / 注册 —— **真的走服务端**。
   *
   * 以前这里只做正则校验，然后直接 `loggedIn = true; route = 'home'`，
   * 所以随便输 11 位手机号 + 任意 6 位数字都能"进"，看起来像登进了某个不存在的家。
   * 现在：
   *   · 登录：账号必须已在 `app_user` 里（服务端 verify 不给 token 就报错）；
   *   · 注册：由服务端建账号并返回 token；
   *   · 失败就把服务端原话显示出来，不放行。
   */
  async doLogin(): Promise<void> {
    if (this.loginBusy) {
      return;
    }
    const phoneRe: RegExp = new RegExp('^1[0-9]{10}$');
    const codeRe: RegExp = new RegExp('^[0-9]{6}$');
    if (this.loginMode === 'register' && this.loginName.trim() === '') {
      this.loginErr = '请填写您的称呼';
      return;
    }
    if (this.loginMode === 'register' && this.loginRole === '') {
      this.loginErr = '请选择您的身份';
      return;
    }
    if (this.loginMode === 'register' && this.loginRole === 'guardian') {
      const devRe: RegExp = new RegExp('^[A-Z0-9][A-Z0-9-]{5,19}$');
      if (!devRe.test(this.loginDevId.trim())) {
        this.loginErr = '请输入设备 ID';
        return;
      }
      if (this.loginCommunity.trim() === '') {
        this.loginErr = '请填写所在小区';
        return;
      }
      if (this.loginAddr.trim() === '') {
        this.loginErr = '请填写楼栋门牌';
        return;
      }
    }
    if (this.loginMode === 'register' && this.loginRole !== 'guardian' && this.loginUnit === '') {
      this.loginErr = '请选择您所属的' + this.unitWord();
      return;
    }
    if (!phoneRe.test(this.loginPhone)) {
      this.loginErr = '手机号需要是 11 位数字';
      return;
    }
    if (!codeRe.test(this.loginCode)) {
      this.loginErr = '请填写 6 位验证码';
      return;
    }
    this.loginErr = '';
    // ---- 去服务端换 token：拿不到就不放行 ----
    this.loginBusy = true;
    const phone: string = this.loginPhone.trim();
    const code: string = this.loginCode.trim();
    try {
      if (this.loginMode === 'register') {
        await registerWith(phone, code, this.loginName.trim());
      } else {
        await loginWith(phone, code);
      }
    } catch (e) {
      const err: Error = e as Error;
      this.loginErr = err.message === undefined ? '登录失败，请稍后重试' : err.message;
      this.loginBusy = false;
      return;
    }
    this.loginBusy = false;
    /*
     * ⚠️ 身份不由注册页自选决定。
     * 谁能看哪台设备是 user_device_binding 里的事，登录后由 loadReal() 依据
     * 服务端下发的 device.role 派生（applyServerRole）。注册页选的身份只用来
     * 决定要填哪些资料（所属网格 / 单位），不参与鉴权 —— 否则「自己选个监护人」
     * 就能看别人家的告警。
     */
    if (this.loginMode === 'register' && this.loginRole !== '') {
      this.forceForbidden = false;
      this.myUnit = this.loginRole === 'guardian' ? '' : this.loginUnit;
      // 只记文案用的身份；真正的 role 仍然等 loadReal() 按绑定关系派生
      this.wantedRole = this.loginRole;
    }
    if (this.loginName.trim() !== '') {
      this.myName = this.loginName.trim();
    }
    this.myPhone = this.loginPhone;
    // 住址统一存成「小区 · 楼栋门牌」：只写门牌，上门的人在小区门口就断了线索
    const isGuardianReg: boolean = this.loginMode === 'register' && this.loginRole === 'guardian';
    const fullAddr: string = this.loginCommunity.trim() === ''
      ? this.loginAddr.trim()
      : this.loginCommunity.trim() + ' · ' + this.loginAddr.trim();
    if (isGuardianReg && fullAddr !== '') {
      this.myAddr = fullAddr;
    }
    // 注册时填了设备 ID：真的去建绑定（服务端要求该设备已上报过）。
    // 绑定成功后立刻把住址写进服务端 —— 以前只存在本地，换手机就没了，网格员也拿不到地址。
    // 失败不阻断登录 —— 设备可能还没上电，之后在「设备 → 添加设备」里重试。
    if (isGuardianReg && this.loginDevId.trim() !== '') {
      const did: string = this.loginDevId.trim();
      const who: string = this.loginName.trim();
      const dn: string = who === '' ? '监测终端' : who + '家';
      const addrToSave: string = fullAddr;
      addDeviceToAccount(did, dn, '').then(() => {
        if (addrToSave !== '') {
          updateElder(did, '', addrToSave, '').catch(() => {
            // 住址没存上不影响登录：个人信息页可以再保存一次
          });
        }
      }).catch(() => {
        // 静默失败：登录后设备页会显示真实原因（未上报 / 已被绑定）
      });
    }
    this.loggedIn = true;
    this.tab = 'home';
    this.route = 'home';
    this.loginPhone = '';
    this.loginCode = '';
    this.loginName = '';
    this.loginRole = '';
    this.loginDevId = '';
    this.loginAddr = '';
    this.loginCommunity = '';
    this.loginUnit = '';
    this.unitOptions = [];
    this.unitOpen = false;
    this.unitAdding = false;
    this.unitDraft = '';
    this.unitErr = '';
    this.codeSent = false;
    this.codeWait = 0;
    this.scroller.scrollEdge(Edge.Top);
    // 换账号 → 上一份数据必须清掉，否则会看到"上一个人的家"
    this.reloadAfterLogin();
    // 长连接要重建：服务端是按旧 token 里的 userId 注册的，
    // 不断开就重连会一直收到"上一个人"的推送（越权）。
    REALTIME.stop();
    this.startRealtime();
  }

  /**
   * 登录成功后重置数据层并用新 token 重拉。
   *
   * 服务端所有接口都按 JWT 里的 userId 鉴权、按绑定关系返回设备 ——
   * 所以清空本地再拉，天然只会拿到这个账号能看的东西。
   */
  reloadAfterLogin(): void {
    this.real = new RealSnapshot();
    this.cloud = new CloudSnapshot();
    this.realErr = '';
    this.cloudError = '';
    this.cloudStale = false;
    this.alerts = [];
    this.devices = [];
    this.knownAlertIds = new Set<number>();
    this.announcedClearedIds = new Set<number>();
    this.noticeId = '';
    this.alertBaseline = false;
    this.loadCloud();
    this.loadReal();
  }

  /* ============================================================
     紧急整屏接管（overlay，只有 ACK）
     ============================================================ */
  takeoverContent(): AlertItem {
    const a: AlertItem | null = this.takeoverAlert();
    if (a !== null) {
      return a;
    }
    return new AlertItem('FALL', 'ALERTING', Date.now());
  }

  takeoverTitle(): string {
    // 现场力量（网格员/物业）不在屋里，不能让他们「先离开房间」——那是家属视角
    if (this.role === 'grid_member' || this.role === 'property') {
      return this.takeoverContent().type === 'SMOKE' ? '请立即到场确认' : '需要您立刻确认';
    }
    return this.takeoverContent().type === 'SMOKE' ? '先离开房间' : '需要您立刻确认';
  }

  /**
   * 整屏正文：环境类告警必须带上实时读数。
   *
   * 只说「超出正常范围」等于什么都没说 —— 家属和评审第一句一定是
   * 「多少度 / 多少 ppm」。读数取 5 秒轮询的 shadow，比告警本身还新，
   * 所以对"现在到底多少"这个问题它是准确答案。
   */
  takeoverBody(): string {
    const a: AlertItem = this.takeoverContent();
    /*
     * 读数只有照护角色拿得到（服务端把网格员/物业的 sensors 裁掉了）。
     * 以前这里无条件读 shadow，物业端就会显示「当前浓度 -- ppm」——
     * 与其给一个假的「--」，不如直接说「浓度异常，请到场确认」。
     */
    const hasReadings: boolean = this.role === 'guardian' && this.cloud.ok;
    if (hasReadings && a.type === 'TEMP') {
      const t: string = this.cloud.temp === '' ? '--' : this.cloud.temp;
      const h: string = this.cloud.humidity === '' ? '--' : this.cloud.humidity;
      // 只说超的那一项，别把没超的也报进去
      if (a.cause === 'temp') {
        return '当前温度 ' + t + '℃，超出设定范围';
      }
      if (a.cause === 'humi') {
        return '当前湿度 ' + h + '%RH，超出设定范围';
      }
      return '当前温度 ' + t + '℃ · 湿度 ' + h + '%RH，超出设定范围';
    }
    if (hasReadings && a.type === 'SMOKE') {
      const g: string = this.cloud.gas === '' ? '--' : this.cloud.gas;
      return '当前浓度 ' + g + ' ' + CLOUD.gasUnit + '，请立即开窗并离开房间';
    }
    // 现场力量：没有读数，只说要做什么
    if (a.type === 'SMOKE' && !hasReadings) {
      return '检测到烟雾 / 可燃气体浓度异常，请立即到场确认';
    }
    // 人力触发的告警被现场取消后，正文不能再写「未取消」——那是自相矛盾
    if (a.deviceClearedAt > 0) {
      if (a.type === 'SOS' || a.type === 'K3') {
        return '老人按下求助按钮后又在设备上取消，现场情况仍需确认';
      }
      if (a.type === 'FALL') {
        return '检测到跌倒后，设备上已解除报警；是否有人受伤仍需确认';
      }
      if (a.type === 'SMOKE') {
        return '可燃气体曾超过阈值，设备端已解除；仍建议到场确认有无泄漏';
      }
    }
    return typeOf(a.type).fact;
  }

  typeOfFire(t: string): boolean {
    return typeOf(t).fire;
  }

  takeoverSteps(): string[] {
    const a: AlertItem = this.takeoverContent();
    if (this.role === 'grid_member') {
      return ['带上地址与联系人，现在就出门', '到现场先确认人的情况', '处置完在 App 里点一下'];
    }
    if (this.role === 'property') {
      if (a.type === 'SMOKE' || this.typeOfFire(a.type)) {
        return ['先确认消防与燃气设备状态', '到现场后不要使用任何电器', '通知物业主管，并联系家属'];
      }
      return ['带上地址与联系人，现在就上门', '到现场先确认人的情况', '联系家属与网格员'];
    }
    if (a.type === 'SMOKE') {
      return ['先离开房间，到通风处', '打开窗户，不要使用任何电器', '打电话给家人，或让物业上门'];
    }
    return ['打电话给' + this.elderName() + '，确认情况', '联系不上时，请网格员上门查看', '已为你记下时间，处置后填写结果'];
  }

  takeoverBtnLabel(): string {
    if (this.role === 'grid_member') {
      return '我 现 在 就 去';
    }
    if (this.role === 'property') {
      return '我 已 知 晓，去 现 场';
    }
    if (this.takeoverContent().type === 'SMOKE') {
      return '我 已 离 开，联 系 家 人';
    }
    return '我 这 就 联 系';
  }

  /**
   * 整屏底部「已通知谁」。
   *
   * 只按真实成员列表说：服务端 pushTargets 里除了自己还有谁，就说通知了几位；
   * 拉不到成员就只说「已通知其他成员」—— 以前这里写死「张伟 / 王秀英」，
   * 换个账号登录就变成给别人看的假信息。
   */
  takeoverNotified(): string {
    let others: number = 0;
    const names: string[] = [];
    for (let i = 0; i < this.members.length; i++) {
      const isSelf: boolean = this.myName !== '' && this.members[i].nickname === this.myName;
      if (!isSelf) {
        others = others + 1;
        const n: string = this.members[i].nickname || '';
        if (n !== '') {
          names.push(n + '（' + this.memberRoleLabel(this.members[i].role || '') + '）');
        }
      }
    }
    if (others === 0) {
      return '已推送到这台设备的全部成员';
    }
    if (names.length === 0) {
      return '已通知其他 ' + others.toString() + ' 位成员';
    }
    return '已通知 ' + names.join(' · ');
  }

  takeoverMore(): string {
    const a: AlertItem = this.takeoverContent();
    const others: AlertItem[] = this.alerts.filter((x: AlertItem) =>
      x.id !== a.id && x.state === 'ALERTING');
    if (others.length === 0) {
      return '';
    }
    const late: AlertItem[] = others.filter((x: AlertItem) => x.arrivedDuringTakeover);
    if (late.length > 0) {
      return '同时：' + typeOf(late[0].type).room + '检测到' + typeOf(late[0].type).name
        + ' —— 处置完这条后再看';
    }
    const names: string[] = others.map((x: AlertItem) => typeOf(x.type).name);
    return '另有 ' + others.length.toString() + ' 条待处理（' + names.join(' · ') + '）';
  }

  @Builder TakeoverView() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({ angle: 180, colors: this.th().gradCrit })

      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [['#2EFFFFFF', 0], ['#00FFFFFF', 0.5]]
        })

      Column() {
        Row() {
          Text(fmtClock(Date.now()))
            .fontSize(12.5)
            .fontColor('#A6FFFFFF')
          Blank()
          Text(this.appOffline ? '● 手机没网' : '● 已联网')
            .fontSize(12.5)
            .fontColor('#A6FFFFFF')
        }
        .width('100%')
        .padding({ top: 16 })

        Text(this.elapsedText(this.takeoverContent().ts))
          .fontSize(32)
          .fontColor('#F0FFFFFF')
          .margin({ top: 18 })

        Row() {
          Text('!')
            .fontSize(26)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
        }
        .width(56)
        .height(56)
        .borderRadius(28)
        .justifyContent(FlexAlign.Center)
        .border({ width: 2.5, color: '#E6FFFFFF' })
        .margin({ top: 20 })
        .opacity(this.pulseOn ? 0.55 : 1)
        .animation({ duration: 900, curve: Curve.EaseInOut })

        Text(this.takeoverTitle())
          .fontSize(40)
          .lineHeight(48)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .margin({ top: 18 })
          .textAlign(TextAlign.Center)
          .width('100%')
          // 与原型里那段 sr-only 文案等价：读屏软件念出来是一句完整的紧急播报
          .accessibilityText('紧急。' + this.alertTitle(this.takeoverContent()) +
            '告警。已通知家人。现在可以做的：' + this.takeoverSteps()[0])

        Text(this.takeoverBody())
          .fontSize(19)
          .lineHeight(29)
          .fontColor('#E6FFFFFF')
          .margin({ top: 12 })
          .textAlign(TextAlign.Center)
          .width('100%')

        if (this.takeoverContent().deviceClearedAt > 0) {
          // 人力触发的告警即使已被现场取消，也要说清楚「为什么还弹」——
          // 否则家属会以为 App 出了问题，或者误以为老人已经没事了
          Text('设备端已解除（老人取消 / 读数回落），但这次报警仍需要您确认')
            .fontSize(15)
            .lineHeight(22)
            .fontColor(Color.White)
            .width('100%')
            .padding({ left: 12, right: 12, top: 10, bottom: 10 })
            .margin({ top: 12 })
            .borderRadius(10)
            .backgroundColor('#33FFFFFF')
            .textAlign(TextAlign.Center)
        }

        Column() {
          Text('现在可以做的')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#BFFFFFFF')
            .width('100%')
            .margin({ bottom: 10 })
          ForEach(this.takeoverSteps(), (s: string, idx: number) => {
            Row() {
              Text((idx + 1).toString())
                .fontSize(16)
                .fontColor('#9EFFFFFF')
                .width(18)
              Text(s)
                .fontSize(16)
                .lineHeight(24)
                .fontColor('#F0FFFFFF')
                .layoutWeight(1)
            }
            .width('100%')
            .margin({ bottom: 8 })
            .alignItems(VerticalAlign.Top)
          }, (s: string) => s)
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 16, bottom: 16 })
        .margin({ top: 22 })
        .borderRadius(16)
        .backgroundColor('#1AFFFFFF')
        .border({ width: 1, color: '#1FFFFFFF' })
        .alignItems(HorizontalAlign.Start)

        if (this.takeoverMore() !== '') {
          Text(this.takeoverMore())
            .fontSize(14)
            .lineHeight(21)
            .fontColor('#E0FFFFFF')
            .width('100%')
            .padding({ left: 14, right: 14, top: 10, bottom: 10 })
            .margin({ top: 12 })
            .borderRadius(10)
            .backgroundColor('#1FFFFFFF')
        }

        Blank()

        Text(this.takeoverBtnLabel())
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().critCanvas)
          .height(56)
          .width('100%')
          .textAlign(TextAlign.Center)
          .borderRadius(14)
          .backgroundColor(Color.White)
          .shadow({ radius: 20, color: '#8C4C050C', offsetX: 0, offsetY: 8 })
          .onClick(() => {
            this.ack(this.takeoverContent().id);
          })

        Text('我已知晓，稍后处置')
          .fontSize(16)
          .fontColor('#D6FFFFFF')
          .height(44)
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 4 })
          .decoration({ type: TextDecorationType.Underline, color: '#D6FFFFFF' })
          .onClick(() => {
            this.later(this.takeoverContent().id);
          })

        Text(this.takeoverNotified())
          .fontSize(13)
          .lineHeight(20)
          .fontColor('#B3FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 4 })
      }
      .width('100%')
      .height('100%')
      .padding({ left: 24, right: 24, top: 8, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .zIndex(200)
  }

  /* ============================================================
     抽屉
     ============================================================ */
  @Builder DrawerView() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#6B0B1220')
        .onClick(() => {
          this.drawer = '';
        })

      Column() {
        Row()
          .width(40)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.th().lineStrong)
          .margin({ bottom: 14 })

        // 抽屉内容可能比屏幕高（演示控制台就是），必须能滚：
        // 原来是个裸 Column，「关闭」按钮会被顶到屏幕外，点了也没反应
        Scroll() {
          Column() {
            if (this.drawer === 'theme') {
              this.ThemeSheet()
            } else if (this.drawer === 'baseline') {
              this.BaselineSheet()
            } else if (this.drawer === 'demo') {
              this.DemoSheet()
            } else if (this.drawer === 'profile') {
              this.ProfileSheet()
            } else if (this.drawer === 'notify') {
              this.NotifySheet()
            }
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: '80%' })
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 22 })
      .borderRadius({ topLeft: 28, topRight: 28 })
      .backgroundColor(this.th().surface)
      .shadow({ radius: 48, color: this.th().shadow3, offsetX: 0, offsetY: 16 })
    }
    .width('100%')
    .height('100%')
    .zIndex(190)
  }

  @Builder SheetTitle(title: string) {
    Text(title)
      .fontSize(20)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text1)
      .width('100%')
  }

  @Builder ThemeSheet() {
    this.SheetTitle('主题')
    Text('深色主题是这个产品的第二主场：晚上看简报时更安静，而不是把界面简单调暗。')
      .fontSize(14.5)
      .lineHeight(23)
      .fontColor(this.th().text2)
      .width('100%')
      .margin({ top: 6, bottom: 14 })

    this.ThemeOpt('auto', '跟随系统')
    this.ThemeOpt('light', '浅色')
    this.ThemeOpt('dark', '深色')

    Text('完成')
      .fontSize(16)
      .fontColor(this.th().text1)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .border({ width: 1, color: this.th().lineStrong })
      .margin({ top: 6 })
      .onClick(() => {
        this.drawer = '';
      })
  }

  @Builder BaselineSheet() {
    this.SheetTitle('作息基线说明')
    Text('系统会用 ' + this.baselineDays().toString()
      + ' 天时间了解这个家平常是什么样：几点起床、一天活动多少次、夜里起夜几次。之后每天拿今天和这个「平常」比。\n\n'
      + '这不是一个你可以调整的设置项。它只说明一件事：系统现在了解你家到什么程度。\n\n'
      + '现在第 ' + this.baselineOn().toString() + ' 天，还在了解中，此时的提醒会比学习期结束后更保守。')
      .fontSize(15.5)
      .lineHeight(28)
      .fontColor(this.th().text1)
      .width('100%')
      .margin({ top: 10 })
    this.TipBox('设备上的屏幕也写着同一句话：「' + this.baselineText()
      + '」。两端用同一句话，是为了让家人和老人看到同一个事实。', 'off')
    Text('知道了')
      .fontSize(16)
      .fontColor(this.th().text1)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .border({ width: 1, color: this.th().lineStrong })
      .margin({ top: 14 })
      .onClick(() => {
        this.drawer = '';
      })
  }

  /* ============================================================
     演示控制台（工具层，不属于产品界面）
     ============================================================ */
  /**
   * 演示控制台。
   * 注意：涉及「是否选中」的判断一律在这里现读状态（this.xxx），
   * 不要当参数传进来 —— @Builder 参数按值传递，状态变了不会刷新。
   */
  @Builder DemoSheet() {
    this.SheetTitle('演示控制台')
    Text('切换家的状态、注入事件、切换角色 —— 只改数据，结论仍由 deriveHomeSafety() 推导。')
      .fontSize(13)
      .lineHeight(20)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 6, bottom: 12 })

    Row() {
      Column() {
        Text('悬浮入口')
          .fontSize(15)
          .fontColor(this.th().text1)
        Text('演示时右下角常驻一个「演示」按钮，随时调出面板')
          .fontSize(12.5)
          .lineHeight(18)
          .fontColor(this.th().text3)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: this.demoFab })
        .selectedColor(this.th().brandFill)
        .onChange((isOn: boolean) => {
          this.demoFab = isOn;
        })
    }
    .width('100%')
    .padding({ left: 12, right: 4, top: 10, bottom: 10 })
    .margin({ bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(12)
    .backgroundColor(this.th().sunken)

    Text('家的状态')
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ bottom: 8 })

    Flex({ wrap: FlexWrap.Wrap }) {
      this.SceneBtn('安全', 'normal')
      this.SceneBtn('注意', 'watch')
      this.SceneBtn('紧急', 'critical')
      this.SceneBtn('监测受限', 'restricted')
    }
    .width('100%')

    Text('家的状态 ' + this.levelName() + ' · 待处置 ' + this.openCount().toString()
      + ' · 当前结论 ' + this.heroData().concl)
      .fontSize(12.5)
      .lineHeight(19)
      .fontColor(this.th().text3)
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .margin({ top: 4, bottom: 12 })
      .borderRadius(8)
      .backgroundColor(this.th().sunken)

    Text('注入事件')
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ bottom: 8 })

    Flex({ wrap: FlexWrap.Wrap }) {
      this.InjectBtn('跌倒 L3', 'FALL', 'FALL')
      this.InjectBtn('求助 L3', 'SOS', 'SOS')
      this.InjectBtn('烟雾/燃气 L3', 'SMOKE', 'SMOKE')
      this.InjectBtn('K3 报警 L3 · 震动', 'K3', 'K3')
      this.InjectBtn('再叠加一条', 'MULTI', 'INACTIVITY')
      this.InjectBtn('设备离线', 'OFFLINE', 'OFFLINE')
      this.InjectBtn('传感器离线', 'SENSOR', '')
      this.InjectBtn('电量低', 'LOWBAT', '')
      this.AppOffBtn()
    }
    .width('100%')

    Text('划掉的按钮 = 当前角色看不到这类告警（物业只看消防 / 燃气，网格员只看需要上门的三类）。')
      .fontSize(12)
      .lineHeight(18)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 2, bottom: 10 })

    Text('身份与可见范围')
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 12, bottom: 8 })

    Text('当前身份：' + roleOf(this.role).name
      + '（由服务端绑定关系决定，不能在这里切换 —— 换身份请换账号或让 owner 调整成员）')
      .fontSize(12.5)
      .lineHeight(19)
      .fontColor(this.th().text3)
      .width('100%')

    Text('简报与其它')
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.th().text3)
      .width('100%')
      .margin({ top: 12, bottom: 8 })

    Flex({ wrap: FlexWrap.Wrap }) {
      this.BriefBtn('AI 生成简报', 'llm')
      this.BriefBtn('离线简报', 'template')
      this.BriefBtn('数据不足', 'insufficient')
      this.PlainBtn('越权访问演示', () => {
        this.forceForbidden = true;
        this.drawer = '';
      })
      this.PlainBtn('重置演示', () => {
        this.resetDemo();
        this.drawer = '';
      })
    }
    .width('100%')

    Text('关闭')
      .fontSize(16)
      .fontColor(this.th().text1)
      .height(48)
      .width('100%')
      .textAlign(TextAlign.Center)
      .borderRadius(14)
      .border({ width: 1, color: this.th().lineStrong })
      .margin({ top: 14 })
      .onClick(() => {
        this.drawer = '';
      })
  }

  levelName(): string {
    const lv: string = this.deriveHomeSafety();
    if (lv === 'normal') {
      return '安全';
    }
    if (lv === 'watch') {
      return '注意';
    }
    if (lv === 'critical') {
      return '紧急';
    }
    return '监测受限';
  }

  switchRole(r: string): void {
    this.role = r;
    this.tab = 'home';
    this.route = 'home';
    this.forceForbidden = false;
    this.scroller.scrollEdge(Edge.Top);
  }

  /** 悬浮入口只在「主页面」出现：抽屉、接管、越权、通话时都不该有它 */
  demoFabVisible(): boolean {
    // 演示台会注入本地告警、改简报来源 —— 只在监护人视角提供；
    // 网格员/物业是真实被授权方，不该看到「造事件」的入口
    return this.demoFab && this.loggedIn && this.isMainRoute()
      && !this.forceForbidden && this.role === 'guardian';
  }

  @Builder DemoFab() {
    Row() {
      Row({ space: 5 }) {
        Row()
          .width(5)
          .height(5)
          .borderRadius(2.5)
          .backgroundColor(this.th().brandIcon)
        Text('演示')
          .fontSize(12.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
      }
      .height(28)
      .padding({ left: 11, right: 11 })
      .borderRadius(14)
      .backgroundColor('#E60B1220')
      .shadow({ radius: 12, color: '#330B1220', offsetX: 0, offsetY: 3 })
      .onClick(() => {
        this.drawer = 'demo';
      })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.End)
    .alignItems(VerticalAlign.Bottom)
    .padding({ right: 16, bottom: 112 })
    .hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder SceneBtn(label: string, key: string) {
    Text(label)
      .fontSize(12.5)
      .fontWeight(this.deriveHomeSafety() === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.deriveHomeSafety() === key ? this.th().brandText : this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .backgroundColor(this.deriveHomeSafety() === key ? this.th().brandSoft : '#00000000')
      .border({
        width: 1,
        color: this.deriveHomeSafety() === key ? this.th().brandLine : this.th().lineStrong
      })
      .onClick(() => {
        this.setScene(key);
      })
  }

  /** alertType 为空 = 这类事件与告警类型无关，不置灰 */
  @Builder InjectBtn(label: string, kind: string, alertType: string) {
    Text(label)
      .fontSize(12.5)
      .fontColor(alertType !== '' && !this.typeVisible(alertType)
        ? this.th().textDisabled : this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .border({ width: 1, color: this.th().lineStrong })
      .decoration({
        type: alertType !== '' && !this.typeVisible(alertType)
          ? TextDecorationType.LineThrough : TextDecorationType.None,
        color: this.th().textDisabled
      })
      .onClick(() => {
        this.injectDemo(kind);
      })
  }

  @Builder AppOffBtn() {
    Text('手机没网')
      .fontSize(12.5)
      .fontWeight(this.appOffline ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.appOffline ? this.th().brandText : this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .backgroundColor(this.appOffline ? this.th().brandSoft : '#00000000')
      .border({ width: 1, color: this.appOffline ? this.th().brandLine : this.th().lineStrong })
      .onClick(() => {
        this.injectDemo('APP_OFF');
      })
  }

  @Builder RoleBtn(label: string, key: string) {
    Text(label)
      .fontSize(12.5)
      .fontWeight(this.role === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.role === key ? this.th().brandText : this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .backgroundColor(this.role === key ? this.th().brandSoft : '#00000000')
      .border({ width: 1, color: this.role === key ? this.th().brandLine : this.th().lineStrong })
      .onClick(() => {
        this.switchRole(key);
      })
  }

  @Builder BriefBtn(label: string, key: string) {
    Text(label)
      .fontSize(12.5)
      .fontWeight(this.briefSource === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.briefSource === key ? this.th().brandText : this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .backgroundColor(this.briefSource === key ? this.th().brandSoft : '#00000000')
      .border({
        width: 1,
        color: this.briefSource === key ? this.th().brandLine : this.th().lineStrong
      })
      .onClick(() => {
        this.briefSource = key;
      })
  }

  @Builder PlainBtn(label: string, tap: () => void) {
    Text(label)
      .fontSize(12.5)
      .fontColor(this.th().text2)
      .height(38)
      .padding({ left: 14, right: 14 })
      .margin({ right: 8, bottom: 8 })
      .borderRadius(19)
      .border({ width: 1, color: this.th().lineStrong })
      .onClick(() => {
        tap();
      })
  }

  /* ============================================================
     通话遮罩（App 端唯一动作：发起通话，不裁决现场）
     ============================================================ */
  /** 单个传感器离线：只在家属的看板上、且没有被整屏接管时出现 */
  sensorPopupActive(): boolean {
    return this.sensorPopup && this.role === 'guardian' && this.route === 'home'
      && this.sensorOffline && !this.takeoverActive();
  }

  @Builder SensorPopupView() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#801A0F0C')
        .onClick(() => {
          this.sensorPopup = false;
        })

      Column() {
        Row() {
          AppIcon({ name: 'signal', iconSize: 22, color: this.th().watchStrong, sw: 1.7 })
        }
        .width(44)
        .height(44)
        .borderRadius(13)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.th().watchSoft)
        .border({ width: 1, color: this.th().watchLine })

        Text('客厅传感器离线')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.th().text1)
          .width('100%')
          .margin({ top: 13 })

        Text('已 12 分钟没有收到数据。这段时间的活动记录可能不是最新的，先别据此判断老人的状态。')
          .fontSize(14.5)
          .lineHeight(24)
          .fontColor(this.th().text2)
          .width('100%')
          .margin({ top: 6 })

        Row({ space: 10 }) {
          Text('知道了')
            .fontSize(16)
            .fontColor(this.th().text1)
            .height(48)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor(this.th().surface)
            .border({ width: 1, color: this.th().lineStrong })
            .onClick(() => {
              this.sensorPopup = false;
            })
          Text('查看设备')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .height(48)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .borderRadius(12)
            .backgroundColor(this.th().brandFill)
            .onClick(() => {
              this.sensorPopup = false;
              this.go('device');
            })
        }
        .width('100%')
        .margin({ top: 20 })
      }
      .width('100%')
      .constraintSize({ maxWidth: 320 })
      .padding({ left: 22, right: 22, top: 24, bottom: 18 })
      .borderRadius(18)
      .backgroundColor(this.th().surface)
      .shadow({ radius: 40, color: this.th().shadow3, offsetX: 0, offsetY: 14 })
    }
    .width('100%')
    .height('100%')
    .padding(24)
    .zIndex(185)
  }

  @Builder CallingView() {
    Column() {
      Text('☎')
        .fontSize(40)
        .fontColor(this.th().brandText)
      Text('正在呼叫 ' + this.elderName())
        .fontSize(19)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .margin({ top: 12 })
      Text(this.fmtPhone(this.elderPhone()))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.th().text1)
        .margin({ top: 6 })
      Text('演示界面 · 实际由手机拨号')
        .fontSize(12.5)
        .fontColor(this.th().text3)
        .margin({ top: 8 })
      Text('挂断')
        .fontSize(16)
        .fontColor(this.th().text1)
        .height(48)
        .width('100%')
        .textAlign(TextAlign.Center)
        .borderRadius(14)
        .border({ width: 1, color: this.th().lineStrong })
        .margin({ top: 20 })
        .onClick(() => {
          this.calling = false;
        })
    }
    .width(280)
    .padding({ left: 26, right: 26, top: 30, bottom: 30 })
    .borderRadius(18)
    .backgroundColor(this.th().surface)
    .shadow({ radius: 40, color: this.th().shadow3, offsetX: 0, offsetY: 12 })
    .alignItems(HorizontalAlign.Center)
    .zIndex(260)
    .position({ x: '50%', y: '38%' })
    .translate({ x: -140 })
  }
}

/* ============================================================
   指标卡（独立组件）
   —— 必须做成 @Component 而不是 @Builder：
      @Builder 的参数按值传递，参数变了不会重建卡片体，
      云端每 5 秒刷新一次数据时，卡片会一直停在第一帧的演示值。
   ============================================================ */
@Component
struct MetricCardItem {
  @Prop m: MetricItem = new MetricItem();
  @Prop t: Theme;
  onTap: (id: string) => void = (id: string) => {};

  build() {
    Column() {
      Row() {
        Text(this.m.label)
          .fontSize(15)
          .fontColor(this.m.alarm ? this.t.critStrong : this.t.text2)
        if (this.m.alarm) {
          Row()
            .width(7)
            .height(7)
            .borderRadius(3.5)
            .backgroundColor(this.t.crit)
            .margin({ left: 6 })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Blank()
      Row() {
        Text(this.m.value)
          .fontSize(this.m.mid ? 22 : 40)
          .fontWeight(this.m.mid ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.m.alarm ? this.t.critStrong
            : (this.m.dim ? this.t.text3 : this.t.text1))
        if (this.m.unit !== '') {
          Text(this.m.unit)
            .fontSize(15)
            .fontColor(this.t.text3)
            .margin({ left: 3, bottom: 4 })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)

      Text(this.m.sub)
        .fontSize(13.5)
        .fontColor(this.m.alarm ? this.t.critStrong : this.t.text3)
        .width('100%')
        .margin({ top: 4 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .height(126)
    .padding(16)
    .alignItems(HorizontalAlign.Start)
    .borderRadius(14)
    .backgroundColor(this.m.alarm ? this.t.critSoft
      : (this.m.dim ? this.t.surface2 : this.t.surface))
    .border({
      width: this.m.alarm ? 1.5 : 1,
      color: this.m.alarm ? this.t.critLine
        : (this.m.dim ? this.t.offLine : this.t.line),
      style: this.m.dim ? BorderStyle.Dashed : BorderStyle.Solid
    })
    .onClick(() => {
      if (this.m.tapId !== '') {
        this.onTap(this.m.tapId);
      }
    })
  }
}

@Component
struct MetricWideItem {
  @Prop m: MetricItem = new MetricItem();
  @Prop t: Theme;
  onTap: (id: string) => void = (id: string) => {};

  build() {
    Row() {
      Column() {
        Text(this.m.label)
          .fontSize(15)
          .fontColor(this.m.alarm ? this.t.critStrong : this.t.text2)
        Text(this.m.sub)
          .fontSize(13.5)
          .fontColor(this.m.alarm ? this.t.critStrong : this.t.text3)
          .margin({ top: 4 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text(this.m.value)
        .fontSize(this.m.mid ? 20 : 24)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.m.alarm ? this.t.critStrong
          : (this.m.dim ? this.t.text3 : this.t.text1))
    }
    .width('100%')
    .height(88)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(14)
    .backgroundColor(this.m.alarm ? this.t.critSoft
      : (this.m.dim ? this.t.surface2 : this.t.surface))
    .border({
      width: this.m.alarm ? 1.5 : 1,
      color: this.m.alarm ? this.t.critLine
        : (this.m.dim ? this.t.offLine : this.t.line),
      style: this.m.dim ? BorderStyle.Dashed : BorderStyle.Solid
    })
    .onClick(() => {
      if (this.m.tapId !== '') {
        this.onTap(this.m.tapId);
      }
    })
  }
}
