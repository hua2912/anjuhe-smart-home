/**
 * 系统通知（本地通知）。
 *
 * 为什么要它：告警只在 App 内弹红屏，等于「必须盯着手机看」——
 * 锁屏、切到微信、App 被系统回收，家属就完全不知道老人在求助。
 * 这里用 notificationManager 发一条系统通知：有声音、有横幅、锁屏也看得到。
 *
 * 边界（必须说清，别让人以为接了推送）：
 *   · 这是**本地**通知，由 App 自己在收到告警时发出 → App 进程必须还活着
 *     （前台，或刚切后台还没被冻结）。真要「App 完全没运行也能收到」，
 *     得接厂商推送通道（user_push_token 表已留位，尚未实现）。
 *   · 前台时不发系统通知，避免和整屏红屏重复；前台有红屏 + 震动 + 顶部提示条。
 */
import { notificationManager } from '@kit.NotificationKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

let inited: boolean = false;
/** 应用是否在前台（由 EntryAbility 的 onForeground / onBackground 维护） */
let foreground: boolean = true;
/** 通知是否可用（用户可能关掉了通知权限） */
let enabled: boolean = false;

export function initNotify(ctx: common.UIAbilityContext): void {
  if (inited) {
    return;
  }
  inited = true;
  try {
    notificationManager.isNotificationEnabled().then((on: boolean) => {
      console.info('[anjuhe] notify enabled=' + on);
      if (on) {
        enabled = true;
        return;
      }
      // 只问一次；用户拒绝也不影响 App 其它功能
      notificationManager.requestEnableNotification(ctx).then(() => {
        console.info('[anjuhe] notify granted');
        enabled = true;
      }).catch((e: BusinessError) => {
        console.error('[anjuhe] notify grant failed: ' + e.code + ' ' + e.message);
        enabled = false;
      });
    }).catch((e: BusinessError) => {
      console.error('[anjuhe] notify query failed: ' + e.code + ' ' + e.message);
      enabled = false;
    });
  } catch (e) {
    enabled = false;
  }
}

export function setForeground(fg: boolean): void {
  foreground = fg;
}

/**
 * 发一条告警通知。
 *
 * @param title 标题（已带「安居鹤 · 」前缀由调用方决定）
 * @param text  正文
 * @param id    通知 id：同一 id 会被覆盖，用来避免同一事件反复堆叠
 */
export function notifyAlert(title: string, text: string, id: number = 1001): void {
  // 前台有红屏/提示条，不再叠一条系统通知
  if (!enabled || foreground) {
    console.info('[anjuhe] notify skipped enabled=' + enabled + ' foreground=' + foreground);
    return;
  }
  try {
    const req: notificationManager.NotificationRequest = {
      id: id,
      // 告警类走 SOCIAL_COMMUNICATION：走横幅/提示音，而不是静静躺在通知中心
      notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text,
          additionalText: ''
        }
      }
    };
    notificationManager.publish(req).then(() => {
      console.info('[anjuhe] notify published id=' + id);
    }).catch((e: BusinessError) => {
      // 没有通知权限 / 渠道被关：只记日志，不能影响告警主链路
      console.error('[anjuhe] notify publish failed: ' + e.code + ' ' + e.message);
    });
  } catch (e) {
    // 忽略
  }
}

/** 清掉某条通知（例：用户已经在 App 里处置完） */
export function cancelAlert(id: number = 1001): void {
  try {
    notificationManager.cancel(id).catch(() => {});
  } catch (e) {
    // 忽略
  }
}
