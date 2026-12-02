/**
 * 数据模型 —— 与原型 JS 的 TYPE / ROLE / S 一一对应。
 * 全项目只有一份状态（见 Store.ets），界面全部由它推导，UI 不做二次判断。
 */
import { CLOUD } from '../service/CloudConfig';

export const DAY: number = 86400000;
export const MIN: number = 60000;

export class TypeMeta {
  name: string;
  icon: string;
  level: number;
  room: string;
  why: string;
  fact: string;
  visit: boolean;
  fire: boolean;

  constructor(name: string, icon: string, level: number, room: string,
              why: string, fact: string, visit: boolean = false, fire: boolean = false) {
    this.name = name;
    this.icon = icon;
    this.level = level;
    this.room = room;
    this.why = why;
    this.fact = fact;
    this.visit = visit;
    this.fire = fire;
  }
}

export const TYPES: Map<string, TypeMeta> = new Map<string, TypeMeta>();
TYPES.set('FALL', new TypeMeta('跌倒', 'person', 3, '客厅',
  '检测到跌倒迹象，之后长时间没有活动', '跌倒特征已确认 · 老人未在设备上取消', true));
TYPES.set('SOS', new TypeMeta('紧急求助', 'bell', 3, '客厅',
  '老人按下随身按钮求助，连续 2 次，未取消', '老人按下求助按钮 · 未取消', true));
TYPES.set('SMOKE', new TypeMeta('烟雾 / 可燃气体异常', 'smoke', 3, '厨房',
  '厨房空气中检测到烟雾或可燃气体，已持续 90 秒', '厨房烟雾或可燃气体浓度异常 · 已持续 90 秒', true, true));
TYPES.set('INACTIVITY', new TypeMeta('长时间无活动', 'clock', 3, '卧室',
  '长时间没有活动，门窗为关闭状态', '长时间无活动 · 门窗为关闭状态', true));
/**
 * `ENV_ABNORMAL`（固件的合并 `env` 告警）→ 界面「环境异常」。
 *
 * ⚠️ 名字**不能**叫「温度 / 湿度异常」：固件只有一条 env，服务端要靠属性上报的读数
 * 才能反推是可燃气还是温湿度，而读数每 10 秒才一次，峰值可能没被采到。
 * 判不准的时候说「环境异常」是诚实的；说「温度湿度异常」就是把猜测当结论。
 * 具体哪一项超了，看卡片正文/判定依据里的读数。
 *
 * level 必须是 3 —— 整屏弹出只看 level（见 Index.ets 的 shouldTakeover）。
 */
TYPES.set('TEMP', new TypeMeta('环境异常', 'temp', 3, '厨房',
  '室内环境超出正常范围，需要确认现场情况', '室内环境超出设定范围 · 请确认现场', false));
TYPES.set('OFFLINE', new TypeMeta('设备离线', 'signal', 2, '客厅',
  '已 12 分钟没有收到设备数据', '客厅网关已离线 12 分钟', false));
TYPES.set('BATTERY', new TypeMeta('设备电量低', 'battery', 1, '随身按钮',
  '随身按钮电量 12%，约可用 2 天', '随身按钮电量 12%', false));
/** K3 报警输入（华为云 k3Status = ON）：一律按最高级别处理，弹整屏 + 震动 */
TYPES.set('K3', new TypeMeta(CLOUD.k3Label, 'alert', 3, '客厅',
  '设备 K3 报警输入已触发，需要立即确认现场情况',
  'K3 报警输入已触发 · 请立即确认现场', true, true));

export function typeOf(key: string): TypeMeta {
  const t: TypeMeta | undefined = TYPES.get(key);
  return t === undefined ? TYPES.get('FALL') as TypeMeta : t;
}

export const TYPE_KEYS: string[] = ['FALL', 'SOS', 'SMOKE', 'K3', 'INACTIVITY', 'TEMP', 'OFFLINE', 'BATTERY'];

export class RoleMeta {
  tabs: string[];
  person: string;
  name: string;
  chip: string;
  /** 家属填住址；网格员 / 物业填所属单位，标签不同 */
  addrLabel: string;
  /** 「网格」还是「单位」——文案里到处要用 */
  addrUnit: string;
  /** 可选列表：注册与个人信息共用同一份 */
  addrOptions: string[];

  constructor(tabs: string[], person: string, name: string, chip: string = '',
              addrLabel: string = '', addrUnit: string = '', addrOptions: string[] = []) {
    this.tabs = tabs;
    this.person = person;
    this.name = name;
    this.chip = chip;
    this.addrLabel = addrLabel;
    this.addrUnit = addrUnit;
    this.addrOptions = addrOptions;
  }
}

export const ROLES: Map<string, RoleMeta> = new Map<string, RoleMeta>();
ROLES.set('guardian', new RoleMeta(['home', 'alerts', 'brief', 'me'], '张伟', '子女 / 监护人'));
ROLES.set('grid_member', new RoleMeta(['home', 'alerts', 'me'], '王秀英', '社区网格员',
  '社区网格员 · 只显示需要上门的告警', '所属网格', '网格',
  ['幸福社区 · 第一网格', '幸福社区 · 第二网格', '幸福社区 · 第三网格']));
ROLES.set('property', new RoleMeta(['home', 'alerts', 'me'], '物业值班', '物业值班',
  '物业值班 · 消防燃气与需要到现场的紧急求助', '所属单位', '单位',
  ['幸福社区物业服务中心', '幸福社区 · 东区物业站', '幸福社区 · 西区物业站']));

export function roleOf(key: string): RoleMeta {
  const r: RoleMeta | undefined = ROLES.get(key);
  return r === undefined ? ROLES.get('guardian') as RoleMeta : r;
}

export class Disposal {
  code: string;
  label: string;
  actual: string;
  note: string;
  by: string;

  constructor(code: string, label: string, actual: string, note: string, by: string) {
    this.code = code;
    this.label = label;
    this.actual = actual;
    this.note = note;
    this.by = by;
  }
}

let seq: number = 0;

export class AlertItem {
  id: string = '';
  /**
   * 服务端 alert_event.id。
   * 0 表示这条是客户端合成的（如「云端燃气」临时红卡），没有服务端记录，
   * 此时 ACK / CLEAR / 详情都不能调接口 —— 见 Index.ets 的 canCallServer()。
   */
  serverId: number = 0;
  type: string = 'FALL';
  level: number = 3;
  state: string = 'ALERTING';
  ts: number = 0;
  room: string = '';
  why: string = '';
  visit: boolean = false;
  fire: boolean = false;
  ackedAt: number = 0;
  clearedAt: number = 0;
  /**
   * 设备端解除时刻（老人按 K3 取消 / 环境读数回落）。0 = 现场仍在持续。
   *
   * ⚠️ 与 `state` 是两件事，别混：
   *   · `state === 'CLEARED'` → **人**填了处置结果，事件进「已处置」；
   *   · `deviceClearedAt > 0` → **现场**不再危险，但没人跟进过，
   *     事件**仍然留在「待处置」**（撤销权归现场，处置记录归监护人 —— §8.5）。
   * 所以「待处置 / 已处置」只看 state；deviceClearedAt 只用来打标 + 收回整屏。
   */
  deviceClearedAt: number = 0;
  /**
   * 环境告警的具体原因：`gas` / `temp` / `humi`，空串表示固件没报（老固件）。
   * 只有 `type === 'TEMP'` 时才有意义 —— 决定卡片标题写「温度异常」还是「湿度异常」。
   */
  cause: string = '';
  disposal: Disposal | null = null;
  arrivedDuringTakeover: boolean = false;
  later: boolean = false;

  constructor(type: string, state: string, ts: number) {
    const m: TypeMeta = typeOf(type);
    seq = seq + 1;
    this.id = 'a' + seq.toString();
    this.type = type;
    this.level = m.level;
    this.state = state;
    this.ts = ts;
    this.room = m.room;
    this.why = m.why;
    this.visit = m.visit;
    this.fire = m.fire;
  }
}

export class DeviceItem {
  id: string;
  name: string;
  room: string;
  builtin: string;
  note: string;
  state: string;
  custom: boolean;

  constructor(id: string, name: string, room: string, builtin: string, note: string,
              state: string = 'on', custom: boolean = false) {
    this.id = id;
    this.name = name;
    this.room = room;
    this.builtin = builtin;
    this.note = note;
    this.state = state;
    this.custom = custom;
  }
}

export class DismissRec {
  atState: string;
  atLevel: number;

  constructor(atState: string, atLevel: number) {
    this.atState = atState;
    this.atLevel = atLevel;
  }
}

/* ---------------- 时间与格式 ---------------- */

function pad(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

export function fmtClock(ts: number): string {
  const d = new Date(ts);
  return pad(d.getHours()) + ':' + pad(d.getMinutes());
}

function sameDay(a: Date, b: Date): boolean {
  return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
}

export function dayKey(ts: number): string {
  const d = new Date(ts);
  const n = new Date();
  if (sameDay(d, n)) {
    return '今天';
  }
  if (sameDay(d, new Date(n.getTime() - DAY))) {
    return '昨天';
  }
  return (d.getMonth() + 1).toString() + '月' + d.getDate().toString() + '日';
}

export function fmtRel(ts: number): string {
  return dayKey(ts) + ' ' + fmtClock(ts);
}

export function fmtTimer(ts: number): string {
  const s = Math.max(0, Math.floor((Date.now() - ts) / 1000));
  return pad(Math.floor(s / 60)) + ':' + pad(s % 60);
}

export function isoDate(ts: number): string {
  const d = new Date(ts);
  return d.getFullYear().toString() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate());
}

export function fmtDateLong(ts: number): string {
  const d = new Date(ts);
  const w: string = '日一二三四五六'.charAt(d.getDay());
  return (d.getMonth() + 1).toString() + '月' + d.getDate().toString() + '日 周' + w;
}
