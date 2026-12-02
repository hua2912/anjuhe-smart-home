/**
 * 图标集：24 × 24。
 *
 * 两类来源：
 *   1. 华为 HarmonyOS 官方图标库（developer.huawei.com/consumer/cn/design/harmonyos-icon/）
 *      下载的 SVG，扁平化后放在 resources/base/media，运行时用 Image + fillColor 上色。
 *      文件名保留官方 fileName，便于回溯与更新。
 *   2. 官方图库里没有对应语义的（温度、烟雾、燃气、图表、门窗）继续用内置矢量路径，
 *      保证语义准确，不拿「电池」冒充「温度」。
 */
const PATHS: Map<string, string> = new Map<string, string>();

/** 语义键 -> 官方图标资源（名字与 media 下的文件一致） */
const OFFICIAL: Map<string, Resource> = new Map<string, Resource>();
OFFICIAL.set('home', $r('app.media.ic_public_home'));
OFFICIAL.set('alerts', $r('app.media.ic_public_fail'));
OFFICIAL.set('alert', $r('app.media.ic_public_fail'));
OFFICIAL.set('brief', $r('app.media.ic_public_notes'));
OFFICIAL.set('me', $r('app.media.ic_public_contacts'));
OFFICIAL.set('person', $r('app.media.ic_contacts_nickname'));
OFFICIAL.set('bell', $r('app.media.ic_public_ring'));
OFFICIAL.set('battery', $r('app.media.ic_public_battery'));
OFFICIAL.set('signal', $r('app.media.ic_public_wlan'));
OFFICIAL.set('clock', $r('app.media.ic_public_clock'));
OFFICIAL.set('check', $r('app.media.ic_public_todo'));
OFFICIAL.set('info', $r('app.media.ic_public_detail'));
OFFICIAL.set('shield', $r('app.media.ic_public_security'));
OFFICIAL.set('device', $r('app.media.ic_public_devices_phone'));
OFFICIAL.set('lock', $r('app.media.ic_public_lock'));
OFFICIAL.set('download', $r('app.media.ic_public_download'));
OFFICIAL.set('trash', $r('app.media.ic_public_delete'));
OFFICIAL.set('pause', $r('app.media.ic_public_pause'));
OFFICIAL.set('moon', $r('app.media.ic_public_donotdisturb'));
OFFICIAL.set('sun', $r('app.media.ic_public_brightness'));
OFFICIAL.set('chev', $r('app.media.ic_public_arrow_right'));

export function hasOfficial(name: string): boolean {
  return OFFICIAL.has(name);
}

PATHS.set('home', 'M3 10.5 L12 3 L21 10.5 M5.5 9.5 V20 H18.5 V9.5 M10 20 V14.5 H14 V20');
PATHS.set('alerts', 'M12 3.5 L21.5 20 H2.5 Z M12 9.5 V14.5 M12 17.2 h0.01');
PATHS.set('brief',
  'M8 8.5 h8 M8 12.5 h8 M8 16.5 h5 ' +
  'M6.5 3.5 H17.5 C18.88 3.5 20 4.62 20 6 V18 C20 19.38 18.88 20.5 17.5 20.5 ' +
  'H6.5 C5.12 20.5 4 19.38 4 18 V6 C4 4.62 5.12 3.5 6.5 3.5 Z');
PATHS.set('me', 'M4.8 20.5 c0.9 -3.9 3.8 -6 7.2 -6 s6.3 2.1 7.2 6 ' +
  'M8.4 8 C8.4 6.01 10.01 4.4 12 4.4 C13.99 4.4 15.6 6.01 15.6 8 C15.6 9.99 13.99 11.6 12 11.6 ' +
  'C10.01 11.6 8.4 9.99 8.4 8 Z');
PATHS.set('person', 'M5.5 20.5 c0.6 -4 3.3 -6.2 6.5 -6.2 s5.9 2.2 6.5 6.2 ' +
  'M8.8 7.5 C8.8 5.73 10.23 4.3 12 4.3 C13.77 4.3 15.2 5.73 15.2 7.5 C15.2 9.27 13.77 10.7 12 10.7 ' +
  'C10.23 10.7 8.8 9.27 8.8 7.5 Z');
PATHS.set('bell', 'M18 16 H6 l1.4 -2.3 V10 a4.6 4.6 0 0 1 9.2 0 v3.7 L18 16 Z M10.3 19.2 a1.9 1.9 0 0 0 3.4 0');
PATHS.set('temp', 'M14 14.8 V5 a2 2 0 1 0 -4 0 v9.8 a4 4 0 1 0 4 0 Z');
PATHS.set('smoke', 'M6 15.5 h9.5 a3 3 0 0 0 0.3 -6 a4.5 4.5 0 0 0 -8.6 -1.1 A3.6 3.6 0 0 0 6 15.5 Z M8 19 h8');
PATHS.set('gas', 'M8.2 12.4 c1 -1.2 2 -1.2 3 0 s2 1.2 3 0 M12 7.6 v1.2 ' +
  'M3.8 12 C3.8 7.47 7.47 3.8 12 3.8 C16.53 3.8 20.2 7.47 20.2 12 C20.2 16.53 16.53 20.2 12 20.2 ' +
  'C7.47 20.2 3.8 16.53 3.8 12 Z');
PATHS.set('battery', 'M20.5 11 v2 M6.2 11.2 v2.6 ' +
  'M5.2 8 H15.8 C17.02 8 18 8.98 18 10.2 V13.8 C18 15.02 17.02 16 15.8 16 H5.2 C3.98 16 3 15.02 3 13.8 ' +
  'V10.2 C3 8.98 3.98 8 5.2 8 Z');
PATHS.set('signal', 'M4 15.2 V18 M8.7 12.4 V18 M13.3 9.6 V18 M18 6.8 V18 M3.6 4.6 L20.4 19.4');
PATHS.set('clock', 'M12 7.4 V12 l3.2 2 ' +
  'M3.6 12 C3.6 7.36 7.36 3.6 12 3.6 C16.64 3.6 20.4 7.36 20.4 12 C20.4 16.64 16.64 20.4 12 20.4 ' +
  'C7.36 20.4 3.6 16.64 3.6 12 Z');
PATHS.set('check', 'M4.5 12.6 L9.6 17.6 L19.5 7.4');
PATHS.set('alert', 'M12 4.2 L3.6 19.4 h16.8 L12 4.2 Z M12 10.2 v3.6 M12 16.6 h0.01');
PATHS.set('info', 'M12 11 v5 M12 8 h0.01 ' +
  'M3.6 12 C3.6 7.36 7.36 3.6 12 3.6 C16.64 3.6 20.4 7.36 20.4 12 C20.4 16.64 16.64 20.4 12 20.4 ' +
  'C7.36 20.4 3.6 16.64 3.6 12 Z');
PATHS.set('shield', 'M12 3.4 L19 6 v6 c0 4.2 -2.9 7.4 -7 8.6 C7.9 19.4 5 16.2 5 12 V6 l7 -2.6 Z');
PATHS.set('chart', 'M4 19.5 h16 M7 19.5 V12 M12 19.5 V6.5 M17 19.5 V9.6');
PATHS.set('device', 'M8.5 20 h7 ' +
  'M5.7 5 H18.3 C19.52 5 20.5 5.98 20.5 7.2 V14.8 C20.5 16.02 19.52 17 18.3 17 H5.7 C4.48 17 3.5 16.02 3.5 14.8 ' +
  'V7.2 C3.5 5.98 4.48 5 5.7 5 Z');
PATHS.set('lock', 'M8.4 10.5 V8.2 a3.6 3.6 0 0 1 7.2 0 v2.3 ' +
  'M7 10.5 H17 C18.22 10.5 19.2 11.48 19.2 12.7 V17.8 C19.2 19.02 18.22 20 17 20 H7 C5.78 20 4.8 19.02 4.8 17.8 ' +
  'V12.7 C4.8 11.48 5.78 10.5 7 10.5 Z');
PATHS.set('download', 'M12 4 V14.5 M8.2 11 L12 14.8 L15.8 11 M4.5 19.5 h15');
PATHS.set('trash', 'M5 7 h14 M9.5 7 V4.8 h5 V7 M6.4 7 l0.8 12.2 h9.6 L17.6 7');
PATHS.set('pause', 'M8.2 5.5 H9.4 C10.06 5.5 10.6 6.04 10.6 6.7 V17.3 C10.6 17.96 10.06 18.5 9.4 18.5 ' +
  'H8.2 C7.54 18.5 7 17.96 7 17.3 V6.7 C7 6.04 7.54 5.5 8.2 5.5 Z ' +
  'M14.6 5.5 H15.8 C16.46 5.5 17 6.04 17 6.7 V17.3 C17 17.96 16.46 18.5 15.8 18.5 ' +
  'H14.6 C13.94 18.5 13.4 17.96 13.4 17.3 V6.7 C13.4 6.04 13.94 5.5 14.6 5.5 Z');
PATHS.set('moon', 'M20 14.2 A8.4 8.4 0 0 1 9.8 4 a8.5 8.5 0 1 0 10.2 10.2 Z');
PATHS.set('sun', 'M12 2.8 v2.4 M12 18.8 v2.4 M2.8 12 h2.4 M18.8 12 h2.4 M5.5 5.5 l1.7 1.7 ' +
  'M16.8 16.8 l1.7 1.7 M18.5 5.5 l-1.7 1.7 M7.2 16.8 l-1.7 1.7 ' +
  'M8 12 C8 9.79 9.79 8 12 8 C14.21 8 16 9.79 16 12 C16 14.21 14.21 16 12 16 C9.79 16 8 14.21 8 12 Z');
PATHS.set('chev', 'M9 5.5 L16 12 L9 18.5');
PATHS.set('button',
  'M8.6 5.4 H15.4 C17.32 5.4 18.9 6.98 18.9 8.9 V15.9 C18.9 17.82 17.32 19.4 15.4 19.4 ' +
  'H8.6 C6.68 19.4 5.1 17.82 5.1 15.9 V8.9 C5.1 6.98 6.68 5.4 8.6 5.4 Z ' +
  'M12 9.2 C13.77 9.2 15.2 10.63 15.2 12.4 C15.2 14.17 13.77 15.6 12 15.6 ' +
  'C10.23 15.6 8.8 14.17 8.8 12.4 C8.8 10.63 10.23 9.2 12 9.2 Z');
PATHS.set('door', 'M6 20 V4.5 h12 V20 M9.5 20 h5 M14.6 11.8 h0.01');

export function iconPath(name: string): string {
  const p: string | undefined = PATHS.get(name);
  return p === undefined ? PATHS.get('info') as string : p;
}

@Component
export struct AppIcon {
  @Prop name: string = 'info';
  @Prop iconSize: number = 24;
  @Prop color: ResourceColor = '#0B1220';
  sw: number = 1.6;

  build() {
    if (hasOfficial(this.name)) {
      Image(OFFICIAL.get(this.name))
        .width(this.iconSize)
        .height(this.iconSize)
        // 官方 SVG 用 fill 描述轮廓，fillColor 直接替换填充色，
        // 所以深浅主题切换时图标颜色跟着走，不需要维护两套图。
        .fillColor(this.color)
        .draggable(false)
    } else {
      Shape() {
        Path()
          .commands(iconPath(this.name))
          .stroke(this.color)
          // 线宽与 commands 同处 24 单位的 px 坐标，会随 Shape 一起被等比放大，
          // 所以这里保持设计稿的 1.6（= 1.6/24 × iconSize 的视觉粗细），不要再做任何换算。
          .strokeWidth(this.sw)
          .strokeLineCap(LineCapStyle.Round)
          .strokeLineJoin(LineJoinStyle.Round)
          .fill(Color.Transparent)
      }
      // Path.commands 的单位是 px（见 path.d.ts）；24 单位的图形必须声明成 px2vp(24) 的视口，
      // 否则在 3 倍屏上只占 8vp，图标会缩成一个小点。视口会被 Shape 等比放大到 iconSize。
      .viewPort({ x: 0, y: 0, width: px2vp(24), height: px2vp(24) })
      .width(this.iconSize)
      .height(this.iconSize)
    }
  }
}
