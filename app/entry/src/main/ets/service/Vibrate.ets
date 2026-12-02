/**
 * 报警震动 —— 整屏接管出现期间持续「震一下、停一下」，退出即停。
 *
 * 三个前提：
 *   1. 需要 ohos.permission.VIBRATE（normal 级，模块内声明即可，不弹授权框）；
 *   2. 无马达的设备（模拟器、部分平板）调用会抛错，所以全部 try/catch 吞掉，
 *      不能因为震动失败把报警界面也带崩；
 *   3. 用「定时器 + 短震动」而不是长震动，一是各家马达对单次时长有保护上限，
 *      二是报警需要的是脉动感，和整屏那个呼吸环的节奏对得上。
 */
import { vibrator } from '@kit.SensorServiceKit';

let timer: number = -1;
let running: boolean = false;

/** 单次震动时长（ms）与两次之间的间隔（ms），由 CloudConfig 传入 */
let pulseMs: number = 600;
let gapMs: number = 1100;

function kick(): void {
  const effect: vibrator.VibrateTime = { type: 'time', duration: pulseMs };
  const attr: vibrator.VibrateAttribute = { id: 0, usage: 'alarm' };
  try {
    vibrator.startVibration(effect, attr).catch((e: Error) => {
      // 设备没有马达 / 被系统占用：静默失败，不影响界面
      console.info('[anjuhe] vibrate skipped: ' + e.message);
    });
  } catch (e) {
    console.info('[anjuhe] vibrate unsupported');
  }
}

/** 开始报警震动；已在震动时不重复启动 */
export function startAlarmVibration(duration: number = 600, gap: number = 1100): void {
  if (running) {
    return;
  }
  running = true;
  pulseMs = duration;
  gapMs = gap;
  kick();
  timer = setInterval(() => {
    kick();
  }, gapMs);
  console.info('[anjuhe] alarm vibration on');
}

/**
 * 单次短震动（轻提示用）。
 *
 * 用于「现场已解除、但仍没人确认」这类告警：不该拉整屏红屏，也不该静默 ——
 * 震一下 + 顶部提示条，「按了 K3 又马上取消」这种情况家属/网格员至少知道刚才响过。
 */
export function pulseOnce(ms: number = 320): void {
  const effect: vibrator.VibrateTime = { type: 'time', duration: ms };
  const attr: vibrator.VibrateAttribute = { id: 0, usage: 'notification' };
  try {
    vibrator.startVibration(effect, attr).catch((e: Error) => {
      console.info('[anjuhe] pulse skipped: ' + e.message);
    });
  } catch (e) {
    console.info('[anjuhe] pulse unsupported');
  }
}

/** 停止报警震动（可以重复调用） */export function stopAlarmVibration(): void {
  if (!running) {
    return;
  }
  running = false;
  if (timer >= 0) {
    clearInterval(timer);
    timer = -1;
  }
  try {
    vibrator.stopVibration(vibrator.VibratorStopMode.VIBRATOR_STOP_MODE_TIME).catch(() => {});
  } catch (e) {
    // 忽略
  }
  console.info('[anjuhe] alarm vibration off');
}
