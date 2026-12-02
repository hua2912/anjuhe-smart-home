/**
 * 安居鹤服务端 REST 客户端。
 *
 * 职责只有两件事：
 *   1. 管登录态（演示账号自动登录 + token 缓存 + 401 自动重登一次）；
 *   2. 把服务端 JSON 原样转成强类型对象交给上层。
 *
 * 服务端约定（见《北向接口设计.md》0.4）：
 *   - 除 /api/auth/… 外全部要 `Authorization: Bearer <token>`；
 *   - token 有效期 2 小时（expiresIn 秒），这里提前 5 分钟续；
 *   - 失败响应是 `{code, message, traceId}`，不是 HTTP 标准结构。
 */
import { http } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { CLOUD } from './CloudConfig';

/* ==================== 服务端返回结构 ==================== */

interface SendCodeReq {
  phone: string;
}

interface VerifyReq {
  phone: string;
  code: string;
}

interface RegisterReq {
  phone: string;
  code: string;
  nickname: string;
}

export interface LoginVo {
  token?: string;
  expiresIn?: number;
  needProfile?: boolean;
}

export interface DeviceVo {
  deviceId?: string;
  displayName?: string;
  installLocation?: string;
  /** 老人信息：App 里所有出现姓名/住址/电话的地方都读这三个字段，不写死 */
  elderName?: string;
  elderAddress?: string;
  elderPhone?: string;
  role?: string;
  /** 我在这台设备上是不是 owner（能邀请成员/管理绑定） */
  owner?: boolean;
  bindState?: string;
  online?: boolean;
  homeLevel?: number;
  lastSeenAt?: string;
}

interface DeviceListVo {
  items?: DeviceVo[];
}

export interface AccelVo {
  x?: number;
  y?: number;
  z?: number;
}

/**
 * 传感器快照。
 *
 * ⚠️ 刻意写成 class 而不是 interface：ArkTS 对「空对象字面量」有限制
 * （arkts-no-untyped-obj-literals），而这份数据在设备还没上报时是空的，
 * 上层需要 `new SensorsVo()` 拿一个「全是 undefined」的干净实例来兜底。
 * 字段全是可选，表示「这一拍没报这个属性」，不能用 0 代替（0 是合法读数）。
 */
export class SensorsVo {
  temperature?: number;
  humidity?: number;
  illumination?: number;
  gas?: number;
  presence?: string;
  accelMag?: number;
  accel?: AccelVo;
  fallStatus?: string;
  k3Status?: string;
  doorStatus?: string;
}

export interface HomeStatusVo {
  level?: number;
  reason?: string;
  since?: string;
}

export interface ActiveAlertVo {
  id?: number;
  type?: string;
  level?: number;
  state?: string;
  triggeredAt?: string;
}

export interface ShadowVo {
  deviceId?: string;
  online?: boolean;
  updatedAt?: string;
  homeStatus?: HomeStatusVo;
  sensors?: SensorsVo;
  activeAlert?: ActiveAlertVo;
}

/** 服务端错误体。同样用 class：errOf 兜底时要 new 一个空实例 */
class ErrorVo {
  code?: string;
  message?: string;
  traceId?: string;
}

/* ==================== 异常 ==================== */

/** 带 HTTP 状态码的异常，401 时上层会触发一次重登 */
export class ApiException extends Error {
  status: number;
  code: string;

  constructor(status: number, code: string, msg: string) {
    super(msg);
    this.name = 'ApiException';
    this.status = status;
    this.code = code;
  }
}

/* ==================== 地址探测 ==================== */

/**
 * 真正可用的服务端地址。
 *
 * 模拟器与真机看到的「电脑地址」不同：模拟器在 QEMU NAT 里，宿主机固定是 10.0.2.2；
 * 真机只能用局域网 IP。所以首次请求前按顺序探一次 /api/health，
 * 第一个通的就缓存下来，后续所有请求都走它，只付一次探测成本。
 */
let resolvedBase: string = '';
/** 最后一次探测失败的原因，透出来给界面显示 —— 否则「被明文策略拦」会伪装成「网络不通」 */
let lastProbeError: string = '';

/**
 * 探测某个候选地址是否可用：打一次 /api/health，2.5 秒内必须回。
 *
 * 为什么超时要短：这个函数在首次请求时会串行试多个地址（真机地址、模拟器 10.0.2.2、
 * 127.0.0.1）。若每个给 8 秒，最坏要等 24 秒用户才看到错误 —— 现场会以为 App 卡死。
 * 2.5 秒足够局域网内建连 + 返回，不可达的地址也能快速失败。
 *
 * 失败原因记进 lastProbeError 并原样上抛给界面：被明文 HTTP 策略拦、DNS 失败、
 * 连接被拒是三种完全不同的故障，混成一句"网络不通"现场根本没法查。
 */
async function probeHealth(url: string): Promise<boolean> {
  try {
    const resp: http.HttpResponse = await client().request(url + '/api/health', {
      method: http.RequestMethod.GET,
      connectTimeout: 2500,
      readTimeout: 2500,
      expectDataType: http.HttpDataType.STRING
    });
    return resp.responseCode >= 200 && resp.responseCode < 300;
  } catch (e) {
    const err: Error = e as Error;
    lastProbeError = err.message === undefined ? '' : err.message;
    return false;
  }
}

/**
 * 选一个能用的服务端地址并缓存到 resolvedBase。
 *
 * 只探一次：探测结果进程内有效，后续所有请求直接用缓存 ——
 * 15 秒一轮轮询，每次都探三个地址等于自己给自己加延迟。
 *
 * ⚠️ WebSocket 必须复用这个结果（见 resolveHttpBase），不能自己再探一遍：
 * 两条链路各自探测有可能选中不同地址，出现"接口通、推送不通"这种最难查的状态。
 */
async function resolveBase(): Promise<string> {
  if (resolvedBase !== '') {
    return resolvedBase;
  }
  const list: string[] = [CLOUD.baseUrl];
  for (let i = 0; i < CLOUD.fallbackBaseUrls.length; i++) {
    list.push(CLOUD.fallbackBaseUrls[i]);
  }

  const failed: string[] = [];
  for (let i = 0; i < list.length; i++) {
    const url: string = list[i];
    const ok: boolean = await probeHealth(url);
    if (ok) {
      resolvedBase = url;
      return url;
    }
    failed.push(url);
  }
  const detail: string = lastProbeError === '' ? '' : ('。底层错误：' + lastProbeError);
  throw new Error('连不上服务端。已尝试：' + failed.join('、') + detail
    + '。请确认服务端已启动、手机/模拟器与电脑网络可达。');
}

/**
 * 对外暴露「当前可用的服务端地址」。
 * WebSocket 要连的是同一台机器（http → ws 换协议头），
 * 不能让 Ws.ets 自己再探一遍 —— 两条链路探出两个地址是灾难（一个能用一个不能用）。
 */
export function resolveHttpBase(): Promise<string> {
  return resolveBase();
}

/* ==================== 内部状态 ==================== */

let memToken: string = '';
let memExpMs: number = 0;
let sharedReq: http.HttpRequest | null = null;

/* ---------- 会话持久化 ----------
 * 为什么要落盘：token 只放内存的话，App 一冷启动就"没登录"，
 * 而以前为了演示方便搞了「启动即用演示账号静默登录」，
 * 那条路径会和登录页抢同一条验证码（60 秒限流 + 用过即失效），
 * 用户点了「获取验证码」再登录就必然报「验证码已过期」。
 * 现在静默登录删掉了，改成把 token 存在 Preferences 里，重启仍然是登录态。
 */
const SESSION_STORE: string = 'anjuhe_session';
const KEY_TOKEN: string = 'token';
const KEY_EXP: string = 'expMs';
let store: preferences.Preferences | null = null;

/** Application/Ability 启动时调一次，把已保存的会话读回内存 */
export function initTokenStore(ctx: common.Context): void {
  let p: preferences.Preferences | null = null;
  try {
    p = preferences.getPreferencesSync(ctx, { name: SESSION_STORE });
  } catch (e) {
    p = null;
  }
  store = p;
  if (p === null) {
    return;
  }
  try {
    const t: string = p.getSync(KEY_TOKEN, '') as string;
    const expStr: string = p.getSync(KEY_EXP, '0') as string;
    const exp: number = Number.parseInt(expStr, 10);
    if (t !== '' && !Number.isNaN(exp) && exp > Date.now()) {
      memToken = t;
      memExpMs = exp;
    }
  } catch (e) {
    memToken = '';
    memExpMs = 0;
  }
}

/**
 * token 持久化到 Preferences —— 冷启动仍是登录态。
 *
 * 只存 token 和过期时间戳，不存手机号、不存用户资料：
 * Preferences 是明文文件，存得越少越安全；真要存敏感数据得用 HUKS 加密。
 *
 * 落盘失败（磁盘满、权限异常）不抛错：本次会话内存里还有 token，
 * 功能不受影响，只是下次启动要重新登录 —— 不能因为存不下就把用户踢出去。
 */
function saveSession(): void {
  // 用局部常量收窄类型：ArkTS 不会对模块级可变变量做 null 收窄
  const p: preferences.Preferences | null = store;
  if (p === null) {
    return;
  }
  try {
    p.putSync(KEY_TOKEN, memToken);
    p.putSync(KEY_EXP, memExpMs.toString());
    p.flushSync();
  } catch (e) {
    // 落盘失败不影响本次会话，只是重启要重新登录
  }
}

function dropSession(): void {
  memToken = '';
  memExpMs = 0;
  const p: preferences.Preferences | null = store;
  if (p === null) {
    return;
  }
  try {
    p.deleteSync(KEY_TOKEN);
    p.deleteSync(KEY_EXP);
    p.flushSync();
  } catch (e) {
    // 忽略
  }
}

/** 当前是否处于有效登录态（未过期） */
export function isLoggedIn(): boolean {
  return memToken !== '' && Date.now() < memExpMs;
}

function client(): http.HttpRequest {
  // 复用连接对象：5 秒一轮的轮询，每次都重建会反复做 TLS 握手
  if (sharedReq === null) {
    sharedReq = http.createHttp();
  }
  return sharedReq;
}

/**
 * 解析后端错误体；解析不出来就返回空的 ErrorVo。
 *
 * 为什么要兜：网关超时、502 页面、反代返回 HTML 时，body 根本不是 JSON。
 * 这时不能让 JSON.parse 的异常覆盖掉真正有用的信息（状态码），
 * 上层会拿到一个 code 为空的对象，仍然能按 "请求失败" 处理。
 */
function errOf(text: string): ErrorVo {
  try {
    return JSON.parse(text) as ErrorVo;
  } catch (e) {
    return new ErrorVo();
  }
}

async function send(path: string, method: http.RequestMethod, body: string,
  token: string): Promise<string> {
  const header: Record<string, string> = {
    'Content-Type': 'application/json'
  };
  if (token !== '') {
    header['Authorization'] = 'Bearer ' + token;
  }

  const options: http.HttpRequestOptions = {
    method: method,
    header: header,
    connectTimeout: 8000,
    readTimeout: 8000,
    expectDataType: http.HttpDataType.STRING
  };
  if (body !== '') {
    options.extraData = body;
  }

  // 地址在首次请求时探测出来（模拟器 / 真机看到的不一样），之后走缓存
  const base: string = await resolveBase();
  const resp: http.HttpResponse = await client().request(base + path, options);
  const text: string = typeof resp.result === 'string' ? resp.result as string : '';

  if (resp.responseCode < 200 || resp.responseCode >= 300) {
    const vo: ErrorVo = errOf(text);
    const code: string = vo.code === undefined ? '' : vo.code;
    const msg: string = vo.message === undefined
      ? ('HTTP ' + resp.responseCode.toString()) : vo.message;
    throw new ApiException(resp.responseCode, code, msg);
  }
  return text;
}

/* ==================== 登录 ==================== */

/**
 * 手动发码（登录/注册页用）。
 * 60 秒内重复调用服务端会回 429，由调用方提示用户稍后再试。
 */
export async function requestCode(phone: string): Promise<void> {
  const req: SendCodeReq = { phone: phone };
  await send('/api/auth/send-code', http.RequestMethod.POST, JSON.stringify(req), '');
}

/**
 * 手动登录：**账号必须已经存在于服务端**。
 *
 * 服务端 `/auth/verify` 对没注册过的手机号会返回 `needProfile=true` 且**不给 token**，
 * 这里直接报错让用户去注册 —— 以前的登录页只做正则校验就 `route='home'`，
 * 所以随便输 11 位数字都能"进"，看起来像进了别人家。
 */
export async function loginWith(phone: string, code: string): Promise<void> {
  const req: VerifyReq = { phone: phone, code: code };
  const text: string = await send('/api/auth/verify', http.RequestMethod.POST,
    JSON.stringify(req), '');
  const vo: LoginVo = JSON.parse(text) as LoginVo;
  if (vo.token === undefined || vo.token === '') {
    throw new Error('这个手机号还没有注册，请先注册');
  }
  memToken = vo.token;
  memExpMs = Date.now() + (vo.expiresIn === undefined ? 7200 : vo.expiresIn) * 1000;
  saveSession();
}

/** 手动注册：服务端建账号（手机号 + 称呼）并直接返回 token */
export async function registerWith(phone: string, code: string, nickname: string): Promise<void> {
  const req: RegisterReq = { phone: phone, code: code, nickname: nickname };
  const text: string = await send('/api/auth/register', http.RequestMethod.POST,
    JSON.stringify(req), '');
  const vo: LoginVo = JSON.parse(text) as LoginVo;
  if (vo.token === undefined || vo.token === '') {
    throw new Error('注册失败：服务端没有返回 token');
  }
  memToken = vo.token;
  memExpMs = Date.now() + (vo.expiresIn === undefined ? 7200 : vo.expiresIn) * 1000;
  saveSession();
}

/** 退出登录：清掉内存 + 磁盘里的 token，避免换账号后还带着上一个人的凭证 */
export function forgetToken(): void {
  dropSession();
}

/**
 * 取当前 token。**没有就报错，绝不静默登录。**
 *
 * 这里以前有一段 `doLogin()`：拿 `CLOUD.phone` + 固定验证码在后台自动换 token。
 * 它的两个后果都很严重：
 *   1. 登录页「随便输个手机号就能进」——其实进的是演示账号，因为后台早就登好了；
 *   2. 它和登录页抢**同一条**验证码（服务端 60 秒限流、验证一次即作废），
 *      用户点「获取验证码」→ 后台把它吃掉 → 用户输码 → 必然「验证码已过期」。
 * 现在凭据只来自登录页，后台只管用。
 */
function ensureToken(): Promise<string> {
  if (memToken !== '' && Date.now() < memExpMs) {
    return Promise.resolve(memToken);
  }
  memToken = '';
  memExpMs = 0;
  return Promise.reject(new ApiException(401, 'NO_TOKEN', '尚未登录，请先用手机号登录'));
}

/** 带鉴权的请求；401 时清 token 重登一次再试 */
async function authed(path: string, method: http.RequestMethod, body: string): Promise<string> {
  const token: string = await ensureToken();
  try {
    return await send(path, method, body, token);
  } catch (e) {
    /*
     * ⚠️ ArkTS 限制（arkts-limited-throw）：catch 到的值是 unknown 类型，
     * 直接 `throw e` 编译不过，只能抛 Error 或其子类。
     * 所以这里按字段判断后重新构造：ApiException 原样重建（保留 status/code），
     * 其它异常包成普通 Error。
     */
    const ae: ApiException = e as ApiException;
    const st: number = ae.status;
    if (st === 401) {
      resetToken();
      const again: string = await ensureToken();
      return await send(path, method, body, again);
    }
    // 普通 Error 没有 status，st > 0 会得到 false，走下面的兜底
    if (st > 0) {
      throw new ApiException(st, ae.code === undefined ? '' : ae.code,
        ae.message === undefined ? '请求失败' : ae.message);
    }
    throw new Error(ae.message === undefined ? '请求失败' : ae.message);
  }
}

/* ==================== 对外业务接口 ==================== */

export function currentToken(): string {
  return memToken;
}

export function resetToken(): void {
  // 服务端已判定无效，磁盘里那份也没必要留了
  dropSession();
}

/** 我绑定的设备列表 */
export async function listDevices(): Promise<DeviceVo[]> {
  const text: string = await authed('/api/devices', http.RequestMethod.GET, '');
  const vo: DeviceListVo = JSON.parse(text) as DeviceListVo;
  return vo.items === undefined ? [] : vo.items;
}

/** 实时影子（含 homeStatus / activeAlert） */
export async function getShadow(deviceId: string): Promise<ShadowVo> {
  const text: string = await authed('/api/devices/' + deviceId + '/shadow',
    http.RequestMethod.GET, '');
  return JSON.parse(text) as ShadowVo;
}

interface UpdateElderReq {
  elderName?: string;
  elderAddress?: string;
  elderPhone?: string;
}

/**
 * 更新老人称呼 / 住址 / 电话（仅设备 owner）。
 *
 * 住址必须是「小区 · 楼栋门牌」的完整写法：只写门牌，上门的人进不了小区。
 * 空串表示不修改（服务端按 null 处理）。
 */
export async function updateElder(deviceId: string, name: string, address: string,
  phone: string): Promise<void> {
  const body: UpdateElderReq = {};
  if (name !== '') {
    body.elderName = name;
  }
  if (address !== '') {
    body.elderAddress = address;
  }
  if (phone !== '') {
    body.elderPhone = phone;
  }
  await authed('/api/devices/' + deviceId + '/elder', http.RequestMethod.PATCH,
    JSON.stringify(body));
}

interface UpdateDeviceReq {
  displayName?: string;
  installLocation?: string;
}

/** 给已添加的设备改名 / 改安装位置（仅 owner；空串表示不修改） */
export async function updateDevice(deviceId: string, displayName: string,
  installLocation: string): Promise<void> {
  const body: UpdateDeviceReq = {};
  if (displayName !== '') {
    body.displayName = displayName;
  }
  if (installLocation !== '') {
    body.installLocation = installLocation;
  }
  await authed('/api/devices/' + deviceId, http.RequestMethod.PATCH, JSON.stringify(body));
}

/** 移除设备（逻辑删除，历史记录保留；仅 owner） */
export async function removeDevice(deviceId: string): Promise<void> {
  await authed('/api/devices/' + deviceId, http.RequestMethod.DELETE, '');
}

/* ==================== 终端下的传感器 ==================== */

/**
 * 一块开发板下的一个传感器。
 *
 * <p>`online` 由服务端逐条算：板载的跟随开发板（没有独立心跳），
 * `external=true` 的外部独立传感器看自己的最后上报时间 —— 它不接板子，板子离线不影响它。
 */
export interface SensorVo {
  sensorKey?: string;
  type?: string;
  name?: string;
  location?: string;
  online?: boolean;
  lastReading?: string;
  lastSeenAt?: string;
  external?: boolean;
}

interface SensorListVo {
  deviceId?: string;
  online?: boolean;
  items?: SensorVo[];
}

/** 这台开发板下挂了哪些传感器 */
export async function listSensors(deviceId: string): Promise<SensorVo[]> {
  const text: string = await authed('/api/devices/' + deviceId + '/sensors',
    http.RequestMethod.GET, '');
  const vo: SensorListVo = JSON.parse(text) as SensorListVo;
  return vo.items === undefined ? [] : vo.items;
}

interface UpdateSensorReq {
  displayName?: string;
  installLocation?: string;
}

/** 改传感器名字 / 安装位置（仅 owner；不能新增传感器） */
export async function renameSensor(deviceId: string, sensorKey: string,
  displayName: string, installLocation: string): Promise<void> {
  const body: UpdateSensorReq = {};
  if (displayName !== '') {
    body.displayName = displayName;
  }
  if (installLocation !== '') {
    body.installLocation = installLocation;
  }
  await authed('/api/devices/' + deviceId + '/sensors/' + sensorKey,
    http.RequestMethod.PATCH, JSON.stringify(body));
}

/* ==================== 绑定 / 成员 / 邀请 ==================== */

interface AddDeviceReq {
  deviceId: string;
  displayName: string;
  installLocation: string;
}

/**
 * 家属添加设备（§8.12）。
 *
 * 必须有真实 deviceId：服务端要求该设备先上报过一次，否则回 DEVICE_NOT_REPORTED。
 * 以前 App 这里只往本地数组 push 一条 `d-<时间戳>`，看起来加上了，其实云端什么都不知道。
 */
export async function addDeviceToAccount(deviceId: string, displayName: string,
  installLocation: string): Promise<DeviceVo> {
  const body: AddDeviceReq = {
    deviceId: deviceId,
    displayName: displayName,
    installLocation: installLocation
  };
  const text: string = await authed('/api/devices', http.RequestMethod.POST, JSON.stringify(body));
  return JSON.parse(text) as DeviceVo;
}
/** 设备成员一行；phone 服务端恒不下发（FR-11.4） */
export interface BindingMemberVo {
  bindingId?: number;
  userId?: number;
  nickname?: string;
  phone?: string;
  role?: string;
  owner?: boolean;
  state?: string;
}

interface BindingListVo {
  items?: BindingMemberVo[];
}

export interface BindingResultVo {
  bindingId?: number;
  status?: string;
}

/** 我收到的待接受邀请 */
export interface InvitationVo {
  bindingId?: number;
  deviceId?: string;
  deviceName?: string;
  role?: string;
}

interface InvitationListVo {
  items?: InvitationVo[];
}

interface InviteReq {
  phone: string;
  role: string;
}

/** 邀请他人连接本机：只有 owner 能调；邀请先挂起，对方接受后才生效 */
export async function inviteMember(deviceId: string, phone: string, role: string): Promise<BindingResultVo> {
  const body: InviteReq = { phone: phone, role: role };
  const text: string = await authed('/api/devices/' + deviceId + '/bindings',
    http.RequestMethod.POST, JSON.stringify(body));
  return JSON.parse(text) as BindingResultVo;
}

/** 设备成员列表（仅 owner 可看） */
export async function listMembers(deviceId: string): Promise<BindingMemberVo[]> {
  const text: string = await authed('/api/devices/' + deviceId + '/bindings',
    http.RequestMethod.GET, '');
  const vo: BindingListVo = JSON.parse(text) as BindingListVo;
  return vo.items === undefined ? [] : vo.items;
}

/** 移除成员或撤销邀请（仅 owner；不能移除自己） */
export async function unbindMember(deviceId: string, bindingId: number): Promise<void> {
  await authed('/api/devices/' + deviceId + '/bindings/' + bindingId.toString(),
    http.RequestMethod.DELETE, '');
}

/** 我收到的待接受邀请 */
export async function listInvitations(): Promise<InvitationVo[]> {
  const text: string = await authed('/api/users/me/invitations',
    http.RequestMethod.GET, '');
  const vo: InvitationListVo = JSON.parse(text) as InvitationListVo;
  return vo.items === undefined ? [] : vo.items;
}

/** 接受邀请：绑定生效，设备出现在我的列表里 */
export async function acceptInvitation(bindingId: number): Promise<BindingResultVo> {
  const text: string = await authed('/api/users/me/invitations/' + bindingId.toString() + '/accept',
    http.RequestMethod.POST, '');
  return JSON.parse(text) as BindingResultVo;
}

/** 拒绝邀请 */
export async function declineInvitation(bindingId: number): Promise<void> {
  await authed('/api/users/me/invitations/' + bindingId.toString(),
    http.RequestMethod.DELETE, '');
}

/* ==================== 告警事件 ==================== */

/** 服务端 alert_event 一行（字段名与《北向接口设计.md》§4 一致） */
export interface AlertVo {
  id?: number;
  type?: string;
  level?: number;
  state?: string;
  source?: string;
  summary?: string;
  triggeredAt?: string;
  receivedAt?: string;
  deliveredLate?: boolean;
  durationSec?: number;
  ackedAt?: string;
  closedAt?: string;
  /** CLEAR 时选的处置结果：FALSE_ALARM / HANDLED_ON_SITE / HANDLED_REMOTE / NO_ONE_HOME / OTHER */
  clearResult?: string;
  /**
   * 设备端解除时刻（老人按 K3 取消 / 读数回落）。
   *
   * ⚠️ 有值 ≠ 已处置：它只表示「现场不再危险」，事件仍在「待处置」，
   * 要等家属填处置结果（state 才会变 CLEARED）。
   * 界面上用来打一个「现场已解除」的标，以及决定要不要收回整屏。
   */
  deviceClearedAt?: string;
  /**
   * 环境告警的具体原因：`gas` / `temp` / `humi`。
   *
   * 固件以前只报 `alarmType=env`，云端只能靠设备影子猜，峰值没采到就分不出来；
   * 现在板子把原因一起报上来，App 直接显示「温度异常 / 湿度异常 / 可燃气异常」。
   * 老固件没有这个字段 → App 退化成「环境异常」。
   */
  cause?: string;
}

export interface AcksVo {
  action?: string;
  role?: string;
  by?: string;
  at?: string;
}

export interface AlertDetailVo extends AlertVo {
  evidence?: Object;
  acks?: AcksVo[];
}

interface EventsPageVo {
  items?: AlertVo[];
  nextCursor?: string;
  serverTime?: string;
}

/** 事件列表；state 为空表示全部 */
export async function listEvents(deviceId: string, state: string, limit: number): Promise<AlertVo[]> {
  let q: string = '?limit=' + limit.toString();
  if (state !== '') {
    q = q + '&state=' + state;
  }
  const text: string = await authed('/api/devices/' + deviceId + '/events' + q,
    http.RequestMethod.GET, '');
  const page: EventsPageVo = JSON.parse(text) as EventsPageVo;
  return page.items === undefined ? [] : page.items;
}

export async function getEventDetail(eventId: number): Promise<AlertDetailVo> {
  const text: string = await authed('/api/events/' + eventId.toString(), http.RequestMethod.GET, '');
  return JSON.parse(text) as AlertDetailVo;
}

interface AckReq {
  note: string;
}

/** 「我这就联系」：只记录，不改事件终态（§8.4 与 CLEAR 物理分离） */
export async function ackEvent(eventId: number): Promise<void> {
  const body: AckReq = { note: '' };
  await authed('/api/events/' + eventId.toString() + '/ack', http.RequestMethod.POST,
    JSON.stringify(body));
}

interface ClearReq {
  result: string;
  remark: string;
}

/** 提交处置结果，事件进入 CLEARED */
export async function clearEvent(eventId: number, result: string, remark: string): Promise<void> {
  const body: ClearReq = { result: result, remark: remark };
  await authed('/api/events/' + eventId.toString() + '/clear', http.RequestMethod.POST,
    JSON.stringify(body));
}

/* ==================== 简报 / 统计 / 基线 ==================== */

export interface BriefingMetricsVo {
  activityCount?: number;
  alertCount?: number;
  offlineMinutes?: number;
  firstActive?: string;
  lastActive?: string;
  nightWakeups?: number;
}

export interface BriefingVo {
  date?: string;
  source?: string;
  metrics?: BriefingMetricsVo;
  text?: string;
  generatedAt?: string;
}

/** 某天的简报；没生成过返回 null（服务端 404 BRIEFING_NOT_READY） */
export async function getBriefing(deviceId: string, date: string): Promise<BriefingVo | null> {
  try {
    const text: string = await authed('/api/devices/' + deviceId + '/briefing?date=' + date,
      http.RequestMethod.GET, '');
    return JSON.parse(text) as BriefingVo;
  } catch (e) {
    const ae: ApiException = e as ApiException;
    if (ae.code === 'BRIEFING_NOT_READY' || ae.status === 404) {
      return null;
    }
    throw new Error(ae.message === undefined ? '简报读取失败' : ae.message);
  }
}

interface BriefingPageVo {
  items?: BriefingVo[];
}

/**
 * 最近 N 天简报（新的在前）。
 *
 * 以前是「今天 / 昨天 / 前天」各打一次单日接口，历史只有 3 天且随天数线性增加请求；
 * 现在一次取回，App 的「历史简报」才真的是历史。
 */
export async function listBriefings(deviceId: string, limit: number): Promise<BriefingVo[]> {
  const text: string = await authed(
    '/api/devices/' + deviceId + '/briefings?limit=' + limit.toString(),
    http.RequestMethod.GET, '');
  const page: BriefingPageVo = JSON.parse(text) as BriefingPageVo;
  return page.items === undefined ? [] : page.items;
}

/** 手动生成当天简报（答辩现场演示用；服务端按天 upsert，天然幂等） */
export async function generateBriefing(deviceId: string): Promise<BriefingVo> {
  const text: string = await authed('/api/devices/' + deviceId + '/briefing/generate',
    http.RequestMethod.POST, '');
  return JSON.parse(text) as BriefingVo;
}

export interface StatsItemVo {
  statDate?: string;
  activityCount?: number;
  hourDist?: number[];
  firstActive?: string;
  lastActive?: string;
  nightWakeups?: number;
  momChange?: number;
}

interface StatsPageVo {
  from?: string;
  to?: string;
  items?: StatsItemVo[];
}

export async function getStats(deviceId: string, from: string, to: string): Promise<StatsItemVo[]> {
  const text: string = await authed(
    '/api/devices/' + deviceId + '/stats/daily?from=' + from + '&to=' + to,
    http.RequestMethod.GET, '');
  const page: StatsPageVo = JSON.parse(text) as StatsPageVo;
  return page.items === undefined ? [] : page.items;
}

/* ---------- 设备阈值（温度 / 湿度 / 可燃气） ---------- */

/**
 * 阈值：期望值 + 设备实际生效值。
 *
 * ⚠️ 这两个必须分开显示。只显示期望值会出现「App 说 40℃，板子还按 35℃ 报警」——
 * 设备离线、刚重启回默认值时都会这样，界面不能替它圆谎。
 */
export interface ThresholdVo {
  tempHigh?: number;
  humiHigh?: number;
  gasHigh?: number;
  appliedTempHigh?: number;
  appliedHumiHigh?: number;
  appliedGasHigh?: number;
  /** DEFAULT / PENDING / SENT / APPLIED / FAILED / QUEUED */
  status?: string;
  lastError?: string;
  updatedAt?: string;
  appliedAt?: string;
  /** 服务端是否配好了下发通道；false 时保存只会入队，不会到设备 */
  channelReady?: boolean;
  /** 服务端环境告警是否已按家属设的值判定（下发失败也生效，避免"设为40℃还在按35℃报警"） */
  cloudJudge?: boolean;
}

interface ThresholdReqVo {
  tempHigh: number;
  humiHigh: number;
  gasHigh: number;
}

export async function getThresholds(deviceId: string): Promise<ThresholdVo> {
  const text: string = await authed('/api/devices/' + deviceId + '/thresholds',
    http.RequestMethod.GET, '');
  return JSON.parse(text) as ThresholdVo;
}

/** 保存阈值；服务端异步下发，返回的 status 只到 SENT，生效要等设备回报 */
export async function saveThresholds(deviceId: string, tempHigh: number, humiHigh: number,
  gasHigh: number): Promise<ThresholdVo> {
  const body: ThresholdReqVo = { tempHigh: tempHigh, humiHigh: humiHigh, gasHigh: gasHigh };
  const text: string = await authed('/api/devices/' + deviceId + '/thresholds',
    http.RequestMethod.PUT, JSON.stringify(body));
  return JSON.parse(text) as ThresholdVo;
}

/* ---------- 周报 / 月报（§5.2） ---------- */

export interface ReportPeriodVo {
  from?: string;
  to?: string;
}

export interface ReportAlertCountVo {
  total?: number;
  byType?: Record<string, number>;
}

export interface ReportBaselineVo {
  phase?: string;
  deltaPct?: number;
  drift?: boolean;
}

export interface PeriodReportVo {
  period?: ReportPeriodVo;
  avgActivityPerDay?: number;
  /** STABLE / UP / DOWN */
  trend?: string;
  trendPct?: number;
  alertCount?: ReportAlertCountVo;
  baselineCompare?: ReportBaselineVo;
  highlights?: string[];
}

/**
 * 周报 / 月报。
 *
 * @param period weekly | monthly
 * @param date   结束日期（yyyy-MM-dd），空串表示到今天
 *
 * 服务端按「自然天数」算日均（7 / 30），离线那几天也会把均值拉低 ——
 * 这是刻意的：界面不能把「设备断了三天」粉饰成「活动量正常」。
 */
export async function getPeriodReport(deviceId: string, period: string,
  date: string): Promise<PeriodReportVo> {
  let path: string = '/api/devices/' + deviceId + '/reports/' + period;
  if (date !== '') {
    path = path + '?date=' + date;
  }
  const text: string = await authed(path, http.RequestMethod.GET, '');
  return JSON.parse(text) as PeriodReportVo;
}

/* ---------- 数据权利工单（§8.2 ~ §8.4） ---------- */

export interface DataRequestAcceptedVo {
  requestId?: string;
  status?: string;
}

export interface DataRequestItemVo {
  requestId?: string;
  type?: string;
  status?: string;
  createdAt?: string;
  finishedAt?: string;
  downloadUrl?: string;
}

interface ExportReqVo {
  format: string;
  from?: string;
  to?: string;
}

/** 发起导出：服务端 202，真正的文件在后台生成，靠 getDataRequest 轮询 */
export async function createExport(deviceId: string, format: string, from: string,
  to: string): Promise<DataRequestAcceptedVo> {
  const body: ExportReqVo = { format: format };
  if (from !== '') {
    body.from = from;
  }
  if (to !== '') {
    body.to = to;
  }
  const text: string = await authed('/api/devices/' + deviceId + '/exports',
    http.RequestMethod.POST, JSON.stringify(body));
  return JSON.parse(text) as DataRequestAcceptedVo;
}

/** 发起删除：只删采样/统计/简报，告警与安全日志服务端刻意保留 */
export async function createDelete(deviceId: string, from: string,
  to: string): Promise<DataRequestAcceptedVo> {
  let q: string = '';
  if (from !== '') {
    q = q + (q === '' ? '?' : '&') + 'from=' + from;
  }
  if (to !== '') {
    q = q + (q === '' ? '?' : '&') + 'to=' + to;
  }
  const text: string = await authed('/api/devices/' + deviceId + '/data' + q,
    http.RequestMethod.DELETE, '');
  return JSON.parse(text) as DataRequestAcceptedVo;
}

export async function getDataRequest(requestId: string): Promise<DataRequestItemVo> {
  const text: string = await authed('/api/data-requests/' + requestId,
    http.RequestMethod.GET, '');
  return JSON.parse(text) as DataRequestItemVo;
}

export interface WarmupVo {
  start?: string;
  days?: number;
  elapsedDays?: number;
}

export interface BaselineCurrentVo {
  baselineValue?: number;
  lastUpdateAt?: string;
}

export interface DriftVo {
  flag?: boolean;
  deltaPct?: number;
}

export interface BaselineVo {
  phase?: string;
  warmup?: WarmupVo;
  current?: BaselineCurrentVo;
  drift?: DriftVo;
  note?: string;
}

export async function getBaseline(deviceId: string): Promise<BaselineVo> {
  const text: string = await authed('/api/devices/' + deviceId + '/baseline',
    http.RequestMethod.GET, '');
  return JSON.parse(text) as BaselineVo;
}

/* ==================== 访问记录 / 安全日志 ==================== */

export interface AccessLogVo {
  role?: string;
  actor?: string;
  method?: string;
  api?: string;
  denied?: boolean;
  at?: string;
}

interface AccessLogPageVo {
  items?: AccessLogVo[];
}

/** 「谁看过我家数据」——来自服务端 authz_audit */
export async function getAccessLogs(deviceId: string): Promise<AccessLogVo[]> {
  const text: string = await authed('/api/devices/' + deviceId + '/access-logs',
    http.RequestMethod.GET, '');
  const page: AccessLogPageVo = JSON.parse(text) as AccessLogPageVo;
  return page.items === undefined ? [] : page.items;
}

export interface LogVo {
  id?: number;
  eventId?: number;
  type?: string;
  summary?: string;
  closedAt?: string;
}

interface LogsPageVo {
  items?: LogVo[];
  nextCursor?: string;
}

export async function getLogs(deviceId: string, limit: number): Promise<LogVo[]> {
  const text: string = await authed('/api/devices/' + deviceId + '/logs?limit=' + limit.toString(),
    http.RequestMethod.GET, '');
  const page: LogsPageVo = JSON.parse(text) as LogsPageVo;
  return page.items === undefined ? [] : page.items;
}

/* ==================== 账号 ==================== */

export interface DeviceBriefVo {
  deviceId?: string;
  displayName?: string;
  role?: string;
}

export interface MeVo {
  id?: number;
  nickname?: string;
  /** 完整手机号（服务端不再打码，界面上直接显示可拨打的号码） */
  phone?: string;
  devices?: DeviceBriefVo[];
}

export async function getMe(): Promise<MeVo> {
  const text: string = await authed('/api/users/me', http.RequestMethod.GET, '');
  return JSON.parse(text) as MeVo;
}

/** 主动登录一次（页面首次进入时可预热，避免第一屏空白） */
export async function warmUp(): Promise<void> {
  await ensureToken();
}
