/**
 * 数据层：读一次实时状态，翻译成界面直接能用的文案。
 *
 * 数据来源已经从「直连华为云 IoTDA」换成「自己的 Spring Boot 服务端」：
 *   App → POST /api/auth/verify（拿 token）
 *       → GET /api/devices/{id}/shadow（拿影子 + 家庭状态 + 活跃告警）
 *
 * 之所以要换：直连只能读属性影子，**读不到告警**（告警走 messages/up，不进影子），
 * 更做不了 ACK / CLEAR 闭环、简报、历史统计；而且 AK/SK 打进客户端等于把云账号
 * 密钥交给终端用户，反编译就能取出来。
 *
 * 对外契约保持不变（CloudSnapshot 字段 + fetchSnapshot 签名），
 * 所以 pages/Index.ets 那 7500 行 UI 一行都不用改。
 */
import { CLOUD } from './CloudConfig';
import {
  getShadow, listDevices,
  ShadowVo, SensorsVo, HomeStatusVo, ActiveAlertVo, DeviceVo
} from './Api';

/** 一次读取的结果，字段已经是可直接显示的文案 */
export class CloudSnapshot {
  ok: boolean = false;
  temp: string = '';
  humidity: string = '';
  /** 可燃气体浓度，单位见 CloudConfig.gasUnit（物模型里是 ppm），取整 */
  gas: string = '';
  /** 原始数值，用于判定与展示阈值 */
  gasValue: number = Number.NaN;
  gasAlarm: boolean = false;
  gasHigh: boolean = false;
  /** 人体感应：有人 / 无人 */
  presence: string = '';
  /** 跌倒告警窗口是否有告警 */
  fall: boolean = false;
  /** 光照 lux */
  light: string = '';
  /** K3 报警输入原始值：ON / OFF */
  k3: string = '';
  /** K3 为 ON，需要立刻弹整屏报警并震动 */
  k3Alarm: boolean = false;
  /** 最近上报的「多久以前」 */
  lastActive: string = '';
  deviceId: string = '';
  deviceName: string = '';
  serviceId: string = '';
  updatedAt: number = 0;
  error: string = '';

  /* ---------- 接服务端后新增（界面可选使用，不影响原有渲染） ---------- */
  /** 设备是否在线（服务端按上报时间判定） */
  online: boolean = false;
  /** 门磁：ON = 门开 / OFF = 门关 */
  doorStatus: string = '';
  /** 家庭状态：0 安全 / 1 注意 / 2 紧急 / 3 监测受限 */
  homeLevel: number = 0;
  homeReason: string = '';
  /** 服务端已有的未闭环告警（权威数据源，优先于本地根据阈值推断） */
  activeAlertId: number = 0;
  activeAlertType: string = '';
  /** 账号下绑定的设备台数与在线台数（首页「N 台在线」用它，不用本地演示的 4 台） */
  deviceCount: number = 0;
  onlineCount: number = 0;
}

function errText(e: Object): string {
  const err: Error = e as Error;
  return err.message === undefined || err.message === '' ? '请求失败' : err.message;
}

function relText(ms: number): string {
  if (Number.isNaN(ms) || ms <= 0) {
    return '';
  }
  const min: number = Math.floor((Date.now() - ms) / 60000);
  if (min < 1) {
    return '刚刚';
  }
  if (min < 60) {
    return min.toString() + ' 分钟前';
  }
  const h: number = Math.floor(min / 60);
  if (h < 24) {
    return h.toString() + ' 小时前';
  }
  return Math.floor(h / 24).toString() + ' 天前';
}

/** 把服务端的 ON/OFF 归一化，兼容 true/false 与 1/0 的历史写法 */
function isOn(raw: string): boolean {
  const s: string = raw.toUpperCase();
  return s === 'ON' || s === 'TRUE' || s === '1';
}

/** 读一次实时状态并翻译成界面文案。preferredId 传「当前选中设备」，空则自动取第一台 */
export async function fetchSnapshot(preferredId: string): Promise<CloudSnapshot> {
  const snap: CloudSnapshot = new CloudSnapshot();
  if (!CLOUD.enabled) {
    snap.error = '未启用';
    return snap;
  }

  try {
    // 1) 设备列表：既用于兜底选设备，也用于首页「N 台在线」的真实计数。
    //    以前首页那行读的是本地演示数据，永远写「4 台在线」，跟服务端对不上。
    const list: DeviceVo[] = await listDevices();
    snap.deviceCount = list.length;
    let onlineCount: number = 0;
    for (let i = 0; i < list.length; i++) {
      if (list[i].online === true) {
        onlineCount = onlineCount + 1;
      }
    }
    snap.onlineCount = onlineCount;

    // 2) 确定设备：优先用调用方选中的（多设备切换），其次是配置里的固定值
    let devId: string = preferredId !== '' ? preferredId : CLOUD.deviceId;
    if (devId === '') {
      if (list.length === 0) {
        snap.error = '账号下还没有绑定设备';
        return snap;
      }
      const first: DeviceVo = list[0];
      devId = first.deviceId === undefined ? '' : first.deviceId;
      if (devId === '') {
        snap.error = '设备列表里没有有效的 deviceId';
        return snap;
      }
      snap.deviceName = first.displayName === undefined ? '' : first.displayName;
    } else {
      // 找到选中设备的名字（找不到说明绑定已失效，回退到第一台）
      let found: boolean = false;
      for (let i = 0; i < list.length; i++) {
        // ArkTS 对 list[i].xxx 不做可空收窄，必须先落到确定的局部变量
        const id: string = list[i].deviceId || '';
        if (id === devId) {
          const nm: string = list[i].displayName || '';
          snap.deviceName = nm;
          found = true;
          break;
        }
      }
      if (!found && list.length > 0) {
        const first: DeviceVo = list[0];
        devId = first.deviceId === undefined ? '' : first.deviceId;
        snap.deviceName = first.displayName === undefined ? '' : first.displayName;
        if (devId === '') {
          snap.error = '设备列表里没有有效的 deviceId';
          return snap;
        }
      }
    }
    snap.deviceId = devId;
    snap.serviceId = CLOUD.serviceId;

    // 3) 读影子
    const shadow: ShadowVo = await getShadow(devId);
    snap.online = shadow.online === undefined ? false : shadow.online;

    let sensors: SensorsVo = new SensorsVo();
    if (shadow.sensors !== undefined) {
      sensors = shadow.sensors;
    }

    const t: number = sensors.temperature === undefined ? Number.NaN : sensors.temperature;
    const h: number = sensors.humidity === undefined ? Number.NaN : sensors.humidity;
    const gas: number = sensors.gas === undefined ? Number.NaN : sensors.gas;
    const lux: number = sensors.illumination === undefined ? Number.NaN : sensors.illumination;

    snap.temp = Number.isNaN(t) ? '' : t.toFixed(1);
    snap.humidity = Number.isNaN(h) ? '' : Math.round(h).toString();
    snap.gasValue = gas;
    snap.gas = Number.isNaN(gas) ? '' : Math.max(0, Math.round(gas)).toString();
    snap.gasAlarm = !Number.isNaN(gas) && gas >= CLOUD.gasAlarmLevel;
    snap.gasHigh = !Number.isNaN(gas) && gas >= CLOUD.gasHighLevel;
    snap.light = Number.isNaN(lux) ? '' : Math.round(lux).toString();

    const presenceRaw: string = sensors.presence === undefined ? '' : sensors.presence;
    snap.presence = isOn(presenceRaw) ? '有人'
      : (presenceRaw === '' ? '' : '无人');

    snap.fall = sensors.fallStatus !== undefined && isOn(sensors.fallStatus);
    snap.k3 = sensors.k3Status === undefined ? '' : sensors.k3Status.toUpperCase();
    snap.k3Alarm = isOn(snap.k3);
    snap.doorStatus = sensors.doorStatus === undefined ? '' : sensors.doorStatus.toUpperCase();

    // 4) 家庭状态与活跃告警（服务端的权威判断，优先于本地阈值推断）
    if (shadow.homeStatus !== undefined) {
      const hs: HomeStatusVo = shadow.homeStatus;
      snap.homeLevel = hs.level === undefined ? 0 : hs.level;
      snap.homeReason = hs.reason === undefined ? '' : hs.reason;
    }
    if (shadow.activeAlert !== undefined) {
      const aa: ActiveAlertVo = shadow.activeAlert;
      snap.activeAlertId = aa.id === undefined ? 0 : aa.id;
      snap.activeAlertType = aa.type === undefined ? '' : aa.type;
    }

    // 5) 时间
    const up: string = shadow.updatedAt === undefined ? '' : shadow.updatedAt;
    const upMs: number = up === '' ? Number.NaN : Date.parse(up);
    snap.updatedAt = Number.isNaN(upMs) ? Date.now() : upMs;
    snap.lastActive = relText(snap.updatedAt);

    snap.ok = true;
  } catch (e) {
    snap.error = errText(e as Object);
  }
  return snap;
}
