/**
 * 真实数据聚合层：一次把「这户人家」的所有事实从服务端拉回来。
 *
 * 为什么要有这一层：
 *   改造前 App 的看板/预警/简报/活动规律/访问记录全部读 `seed*()` 与
 *   `briefList()` 等写死数据（源头是原型 ui/data/app-data.json），
 *   服务端接得再好，界面上看到的也还是假数字。
 *   这里统一拉取、统一兜底，Index.ets 只负责把结果画出来。
 *
 * 设计约束：
 *   · **一个子请求失败不影响其它**（设备离线也可能只是想看历史简报）；
 *   · **不做任何假数据兜底** —— 没数据就返回空数组，界面显示诚实的空态；
 *   · 只在进入页面、下拉刷新、以及每 60 秒低频刷新时调用；
 *     5 秒级的高频只走 `/shadow`（见 Cloud.ets），避免把审计表和服务端打爆。
 */
import {
  AlertVo, AccessLogVo, BaselineVo, BriefingMetricsVo, BriefingVo, DeviceVo, MeVo, StatsItemVo,
  getAccessLogs, getBaseline, getMe, getStats, listBriefings, listDevices, listEvents
} from './Api';

/** 一天的简报，已拍平成界面直接可用的字段 */
export class RealBrief {
  /** 0=今天 1=昨天 2=前天 */
  offset: number = 0;
  date: string = '';
  /** llm | template | insufficient */
  source: string = '';
  text: string = '';
  activityCount: number = 0;
  alertCount: number = 0;
  firstActive: string = '';
  lastActive: string = '';
  nightWakeups: number = 0;
}

/** 服务端全量快照 */
export class RealSnapshot {
  ok: boolean = false;
  error: string = '';

  deviceId: string = '';
  deviceName: string = '';
  installLocation: string = '';
  elderName: string = '';
  elderAddress: string = '';
  elderPhone: string = '';
  /** 当前设备上我的角色（GUARDIAN / GRID / PROPERTY，服务端口径） */
  role: string = '';
  /** 我是不是这台设备的 owner（能邀请/移除成员） */
  owner: boolean = false;

  nickname: string = '';
  /** 完整手机号（服务端已不打码） */
  phone: string = '';

  devices: DeviceVo[] = [];
  events: AlertVo[] = [];
  briefs: RealBrief[] = [];
  /** 最近 30 天，按日期升序 */
  stats: StatsItemVo[] = [];
  access: AccessLogVo[] = [];

  baselinePhase: string = '';
  baselineDays: number = 0;
  baselineElapsed: number = 0;
  driftFlag: boolean = false;
}

function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

/** yyyy-MM-dd（本地日期；服务端按 Asia/Shanghai 切日，现场设备与电脑同区） */
function dateStr(msOffsetDays: number): string {
  const d: Date = new Date(Date.now() - msOffsetDays * 86400000);
  return d.getFullYear().toString() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
}

/**
 * yyyy-MM-dd 距今天几天前（0=今天）。
 * 服务端按天返回，界面上的「今天 / 昨天 / 前天」只能由日期反推，不能拿数组下标当 offset ——
 * 中间缺一天（设备离线没生成），下标就会整体错位。
 */
function dayOffset(dateStr: string): number {
  if (dateStr === '') {
    return 0;
  }
  const ms: number = Date.parse(dateStr + 'T00:00:00');
  if (Number.isNaN(ms)) {
    return 0;
  }
  const today: Date = new Date();
  today.setHours(0, 0, 0, 0);
  const diff: number = Math.round((today.getTime() - ms) / 86400000);
  return diff < 0 ? 0 : diff;
}

/**
 * BriefingVo（服务端 DTO）→ RealBrief（界面模型）。
 *
 * offset 是「距今天几天前」，**必须由 date 反推**（见上方 daysAgo 的注释），
 * 不能拿数组下标当 offset —— 中间缺一天（设备离线没生成）会整体错位，
 * 点"昨天"看到的是前天的内容。
 *
 * 每个字段都做 undefined 兜底：ArkTS 里可选属性直接参与运算会拿到 undefined，
 * 拼进字符串就是字面量 "undefined"，界面会显示"活动 undefined 次"。
 */
function toBrief(offset: number, vo: BriefingVo): RealBrief {
  const b: RealBrief = new RealBrief();
  b.offset = offset;
  b.date = vo.date === undefined ? '' : vo.date;
  b.source = vo.source === undefined ? '' : vo.source;
  b.text = vo.text === undefined ? '' : vo.text;
  if (vo.metrics !== undefined) {
    const m: BriefingMetricsVo = vo.metrics;
    b.activityCount = m.activityCount === undefined ? 0 : m.activityCount;
    b.alertCount = m.alertCount === undefined ? 0 : m.alertCount;
    b.firstActive = m.firstActive === undefined ? '' : m.firstActive;
    b.lastActive = m.lastActive === undefined ? '' : m.lastActive;
    b.nightWakeups = m.nightWakeups === undefined ? 0 : m.nightWakeups;
  }
  if (b.date === '') {
    b.date = dateStr(offset);
  }
  return b;
}

/**
 * 只拉告警（轻量，用于 3 秒级高频轮询）。
 *
 * 为什么必须单独开一条快轮询：
 *   fetchReal 要串行打 7 个接口（设备/账号/告警/3 天简报/30 天统计/访问记录/基线），
 *   只能 60 秒一次。但告警的「待处置窗口」很短 —— K3 按一下再按一下解除，
 *   实测只持续 13~43 秒。60 秒轮询基本必然错过 ALERTING 那一刻，
 *   拉到时已经是 CLEARED，App 自然不弹窗（这正是「按 K3 不弹」的直接原因之一）。
 *   所以告警单独走 3 秒轮询，只打一个接口。
 */
export async function fetchAlerts(deviceId: string, limit: number): Promise<AlertVo[]> {
  return await listEvents(deviceId, '', limit);
}

/**
 * 拉全量。deviceId 传空则自动用账号下第一台设备。
 */
export async function fetchReal(deviceId: string): Promise<RealSnapshot> {
  const snap: RealSnapshot = new RealSnapshot();
  try {
    // 1) 设备（同时拿到老人姓名/住址/电话）
    snap.devices = await listDevices();
    let did: string = deviceId;
    if (did === '' && snap.devices.length > 0) {
      const first: DeviceVo = snap.devices[0];
      did = first.deviceId === undefined ? '' : first.deviceId;
    }
    if (did === '') {
      snap.error = '账号下还没有绑定设备';
      return snap;
    }
    snap.deviceId = did;

    for (let i = 0; i < snap.devices.length; i++) {
      if (snap.devices[i].deviceId === did) {
        const d: DeviceVo = snap.devices[i];
        snap.deviceName = d.displayName === undefined ? '' : d.displayName;
        snap.installLocation = d.installLocation === undefined ? '' : d.installLocation;
        snap.elderName = d.elderName === undefined ? '' : d.elderName;
        snap.elderAddress = d.elderAddress === undefined ? '' : d.elderAddress;
        snap.elderPhone = d.elderPhone === undefined ? '' : d.elderPhone;
        // 角色与 owner 只能从服务端拿 —— 本地选身份不算数（谁能看什么由绑定关系决定）
        snap.role = d.role === undefined ? '' : d.role;
        snap.owner = d.owner === true;
        break;
      }
    }

    // 2) 账号（昵称 + 完整手机号）
    try {
      const me: MeVo = await getMe();
      snap.nickname = me.nickname === undefined ? '' : me.nickname;
      snap.phone = me.phone === undefined ? '' : me.phone;
    } catch (e) {
      // 昵称拿不到不影响看板
    }

    // 3) 告警事件（近 50 条，含已闭环 —— 预警页要分「待处置/已处置」）
    try {
      snap.events = await listEvents(did, '', 50);
    } catch (e) {
      snap.events = [];
    }

    /*
     * 4)~7) 简报 / 统计 / 访问记录 / 基线 —— **只有照护角色能看**。
     * 网格员 / 物业调这些接口服务端一律 403（最小必要），
     * 以前每 60 秒白打 6 个必然失败的请求，还会在日志里刷一屏 403。
     */
    const careRole: boolean = snap.role === '' || snap.role === 'GUARDIAN' || snap.role === 'ELDER';

    if (careRole) {
      // 4) 最近 30 天简报（一次查询；没生成过就是没有，不用假文本填）
      try {
        const list: BriefingVo[] = await listBriefings(did, 30);
        const briefs: RealBrief[] = [];
        for (let i = 0; i < list.length; i++) {
          const vo: BriefingVo = list[i];
          const d: string = vo.date === undefined ? '' : vo.date;
          briefs.push(toBrief(dayOffset(d), vo));
        }
        snap.briefs = briefs;
      } catch (e) {
        snap.briefs = [];
      }

      // 5) 近 30 天活动统计
      try {
        snap.stats = await getStats(did, dateStr(29), dateStr(0));
      } catch (e) {
        snap.stats = [];
      }

      // 6) 访问记录
      try {
        snap.access = await getAccessLogs(did);
      } catch (e) {
        snap.access = [];
      }

      // 7) 基线（只读，无开关 —— §8.8）
      try {
        const b: BaselineVo = await getBaseline(did);
        snap.baselinePhase = b.phase === undefined ? '' : b.phase;
        if (b.warmup !== undefined) {
          snap.baselineDays = b.warmup.days === undefined ? 0 : b.warmup.days;
          snap.baselineElapsed = b.warmup.elapsedDays === undefined ? 0 : b.warmup.elapsedDays;
        }
        if (b.drift !== undefined && b.drift.flag !== undefined) {
          snap.driftFlag = b.drift.flag;
        }
      } catch (e) {
        // 基线拿不到不影响看板
      }
    }

    snap.ok = true;
  } catch (e) {
    const err: Error = e as Error;
    snap.error = err.message === undefined || err.message === '' ? '数据加载失败' : err.message;
  }
  return snap;
}
