/**
 * 安居鹤 · 设计令牌
 * 与原型《视觉规范》一一对应：冷蓝纸面 + 蓝(安全) / 石板灰(注意) / 红(紧急) / 沉灰(离线)
 * 红色是全站唯一暖色，且只出现在紧急态。
 */

export class Theme {
  // 纸面 / 卡片 —— 三层明度
  canvas: string = '#F4F7FB';
  surface: string = '#FFFFFF';
  surface2: string = '#FBFCFE';
  sunken: string = '#EEF2F7';
  // 分隔线
  lineSubtle: string = '#E7EAEE';
  line: string = '#D8DFE8';
  lineStrong: string = '#B6C1D0';
  // 文字
  text1: string = '#0B1220';
  text2: string = '#5E6E86';
  text3: string = '#97A5B9';
  textDisabled: string = '#C3CBD8';
  onBrand: string = '#FFFFFF';
  // 品牌
  brandFill: string = '#0F6AEF';
  brandPress: string = '#0A5FD8';
  brandText: string = '#0B63E5';
  brandSoft: string = '#EAF2FF';
  brandLine: string = '#C3DDFF';
  brandIcon: string = '#1677FF';
  // 状态
  safe: string = '#0B63E5';
  safeFill: string = '#0F6AEF';
  safeStrong: string = '#0A5FD8';
  safeSoft: string = '#EAF2FF';
  safeLine: string = '#C3DDFF';

  watch: string = '#5E6E86';
  watchFill: string = '#62718A';
  watchStrong: string = '#4B5A72';
  watchSoft: string = '#EEF2F7';
  watchLine: string = '#D8DFE8';

  crit: string = '#C81E2B';
  critStrong: string = '#A5121F';
  critSoft: string = '#FDEDEE';
  critLine: string = '#F4C9CD';
  critCanvas: string = '#B3121F';

  off: string = '#5E6E86';
  offStrong: string = '#4B5A72';
  offSoft: string = '#EEF2F7';
  offLine: string = '#D8DFE8';

  // 渐变
  gradBrand: Array<[ResourceColor, number]> = [['#1268F0', 0], ['#0F6AEF', 0.45], ['#0A5FD8', 1]];
  gradHero: Array<[ResourceColor, number]> = [['#146EF0', 0], ['#0A4CBE', 1]];
  gradCrit: Array<[ResourceColor, number]> = [['#D0202F', 0], ['#AE1122', 0.48], ['#8B0913', 1]];

  // 阴影
  shadow1: string = '#0F0B1220';
  shadow2: string = '#120B1220';
  shadow3: string = '#290B1220';

  isDark: boolean = false;
}

const LIGHT: Theme = new Theme();

function buildDark(): Theme {
  const t = new Theme();
  t.isDark = true;
  t.canvas = '#0A0F1A';
  t.surface = '#0E1626';
  t.surface2 = '#121B2C';
  t.sunken = '#131C2E';

  t.lineSubtle = '#1C2A3F';
  t.line = '#243350';
  t.lineStrong = '#33456A';

  t.text1 = '#F2F5FA';
  t.text2 = '#9AABC4';
  t.text3 = '#7A8BA6';
  t.textDisabled = '#5C6B84';

  t.brandFill = '#1677FF';
  t.brandPress = '#1268F0';
  t.brandText = '#7FB0FF';
  t.brandSoft = '#0F2649';
  t.brandLine = '#2A4A7A';
  t.brandIcon = '#4E9BFF';

  t.safe = '#7FB0FF';
  t.safeFill = '#1677FF';
  t.safeStrong = '#A9C9FF';
  t.safeSoft = '#0F2649';
  t.safeLine = '#2A4A7A';

  t.watch = '#B0BFD4';
  t.watchFill = '#4E5C73';
  t.watchStrong = '#D0DAE8';
  t.watchSoft = '#1A2436';
  t.watchLine = '#33456A';

  t.crit = '#D22A36';
  t.critStrong = '#FF9CA3';
  t.critSoft = '#2C1216';
  t.critLine = '#5E2229';
  t.critCanvas = '#7C0A15';

  t.off = '#92A2B8';
  t.offStrong = '#B4C1D4';
  t.offSoft = '#16202F';
  t.offLine = '#243350';

  t.gradBrand = [['#1677FF', 0], ['#1268F0', 1]];
  t.gradHero = [['#2A84FF', 0], ['#1268F0', 1]];
  t.gradCrit = [['#B8121F', 0], ['#7C0A15', 0.55], ['#4C050C', 1]];

  t.shadow1 = '#66000000';
  t.shadow2 = '#8C000000';
  t.shadow3 = '#B3000000';
  return t;
}

const DARK: Theme = buildDark();

export function themeOf(dark: boolean): Theme {
  return dark ? DARK : LIGHT;
}
