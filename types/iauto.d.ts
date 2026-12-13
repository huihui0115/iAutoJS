/**
 * iAutoJS v0.2.1 自动化脚本完整 TypeScript 类型声明文件（含极简英文一行流标准库 + TikTok 套件）
 * 适配机型：iPhone 6s Plus / iPhone 7 (iOS 15.x) 至 iPhone 16 Pro Max (iOS 27.0+) 全分辨率通用
 * 用法：在脚本顶部添加 `/// <reference path="../types/iauto.d.ts" />`
 */

/** 屏幕逻辑点矩形（单位：pt） */
interface RectPt {
  x: number;
  y: number;
  width: number;
  height: number;
  centerX: number;
  centerY: number;
}

/** 二维逻辑坐标点（单位：pt） */
interface PointPt {
  x: number;
  y: number;
}

/** 搜索区域矩形元组：[x, y, width, height]（单位：pt） */
type RegionTuple = [number, number, number, number];

/** 内置海外与 TikTok 生态常用应用简称 */
type BuiltinAppName =
  | "tiktok"
  | "tiktok_global"
  | "tiktok_asia"
  | "tiktok_studio"
  | "capcut"
  | "shadowrocket"
  | "quantumultx"
  | "stash"
  | "singbox"
  | "v2box"
  | "potatso"
  | "instagram"
  | "youtube"
  | "facebook"
  | "whatsapp"
  | "telegram"
  | "twitter"
  | "x"
  | "gmail"
  | "outlook"
  | "discord"
  | "reddit"
  | "safari"
  | "appstore"
  | "settings"
  | "photos"
  | "camera"
  | "files"
  | "notes"
  | (string & {});

// ============================================================================
// 一、极简英文一行流全局标准库 (Prelude Standard Library - 零内存释放负担)
// ============================================================================

/**
 * 智能多态拟人点击（自动附加安全内缩随机坐标偏移与 36~76ms 随机按压时长）：
 * - `click(200, 450)`：点击逻辑坐标 (x, y)
 * - `click("Follow", 3000)`：等待包含该文本的原生节点并在安全区内点击
 * - `click(node().type("Button")..., 3000)`：等待选择器命中并点击
 * - `click(nodeObj)`：直接点击已查找到的节点对象
 */
declare function click(x: number, y: number): boolean;
declare function click(target: string | NodeSelector | UINodeObject, timeoutMs?: number): boolean;

/** 精确匹配节点文本并拟人点击 */
declare function clickExact(text: string, timeoutMs?: number): boolean;
/** 按无障碍标识符 (accessibilityIdentifier) 查找并拟人点击（不受多国语言影响，最稳定） */
declare function clickId(id: string, timeoutMs?: number): boolean;
/** 0 等待瞬时检查：若当前屏幕存在目标则立即点击并返回 true，否则立即返回 false */
declare function clickIf(target: string | NodeSelector): boolean;
/** 扫描一次当前屏幕，命中数组中的任意文本或 ID 立即点击 */
declare function clickAny(targets: string[]): boolean;
/** 原生节点树 + Apple Vision OCR 双擎智能点击（原生节点未命中时自动降级为 OCR 识字点击） */
declare function smartClick(text: string, timeoutMs?: number): boolean;

/** 长按坐标或匹配文本的节点（如 TikTok 视频长按呼出 Not interested 菜单） */
declare function longClick(x: number, y: number, durationMs?: number): boolean;
declare function longClick(target: string | NodeSelector | UINodeObject, durationMs?: number): boolean;

/** 拟人双击（不传坐标时默认在屏幕中偏右视频安全区随机位置双击点赞） */
declare function doubleTap(x?: number, y?: number): boolean;

/** 等待包含指定文本或匹配选择器的节点出现，超时返回 null */
declare function wait(target: string | NodeSelector, timeoutMs?: number): UINodeObject | null;
/** 等待精确文本节点出现 */
declare function waitExact(text: string, timeoutMs?: number): UINodeObject | null;
/** 等待指定 ID 的节点出现 */
declare function waitId(id: string, timeoutMs?: number): UINodeObject | null;
/** 等待多个候选关键词任意一个出现，返回命中的关键词（如判断登录态） */
declare function waitAny(targets: string[], timeoutMs?: number): string | null;
/** 等待目标节点或加载提示从屏幕消失 */
declare function waitGone(target: string | NodeSelector, timeoutMs?: number): boolean;
/** 快速判断当前屏幕是否存在指定文本或选择器节点 */
declare function exists(target: string | NodeSelector): boolean;
/** 快速判断当前屏幕是否存在指定 ID 的节点 */
declare function existsId(id: string): boolean;
/** 读取匹配节点的文本内容，未找到返回空字符串 */
declare function readText(target: string | NodeSelector, timeoutMs?: number): string;

/** 拟人贝塞尔曲线滑动 */
declare function swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
/** 全分辨率自适应拟人上滑翻页（ratio 默认 0.52） */
declare function swipeUp(ratio?: number, durationMs?: number): boolean;
/** 全分辨率自适应拟人下滑 */
declare function swipeDown(ratio?: number, durationMs?: number): boolean;
/** 全分辨率自适应拟人左滑 */
declare function swipeLeft(ratio?: number, durationMs?: number): boolean;
/** 全分辨率自适应拟人右滑 */
declare function swipeRight(ratio?: number, durationMs?: number): boolean;
/** iOS 通用屏幕左边缘向右滑动返回上一页 */
declare function back(): boolean;
/** TikTok 专用拟人右手拇指微弧度上拨刷下一条视频（兼容 6sP / 7 / 16PM 全尺寸） */
declare function nextVideo(): boolean;
/** TikTok 拟人下滑回看上一条视频 */
declare function prevVideo(): boolean;
/** 边上滑翻页边查找目标并点击（maxSwipes 默认最多翻 5 屏） */
declare function scrollClick(target: string | NodeSelector, maxSwipes?: number): boolean;

/**
 * 智能文本输入：
 * - `input("hello")`：直接向当前焦点输入框打字
 * - `input("Add comment...", "Nice! 🔥")`：先点击目标输入框聚焦，停顿后再打字
 */
declare function input(text: string): boolean;
declare function input(target: string | NodeSelector, text: string): boolean;

/** 按简称（如 "tiktok"、"shadowrocket"、"settings"）或 Bundle ID 启动应用 */
declare function openApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
/** 强退指定应用 */
declare function killApp(nameOrBundleId: BuiltinAppName): boolean;
/** 强退并重新启动指定应用 */
declare function restartApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
/** 打开 URL 或 DeepLink Scheme */
declare function openLink(url: string, waitMs?: number): boolean;
/** 按下 Home 键回到桌面 */
declare function home(): boolean;
/** 锁屏 */
declare function lock(): boolean;

/** 设置 Vision OCR 识别语种（如英文区设为 `["en-US"]` 在 iPhone 6sP / 7 上速度翻倍） */
declare function setOcrLang(langs: string | string[]): void;
/** 全屏或区域 Vision OCR 识别 */
declare function ocrAll(region?: RegionTuple): OCRItem[];
/** OCR 查找包含指定子串的条目 */
declare function ocrFind(text: string, timeoutMs?: number, region?: RegionTuple): OCRItem | null;
/** OCR 查找指定文字并拟人点击 */
declare function ocrClick(text: string, timeoutMs?: number, region?: RegionTuple): boolean;

/** 获取逻辑点 (x, y) 处的 "#RRGGBB" 颜色 */
declare function getColor(x: number, y: number): string;
/** 比对逻辑点 (x, y) 颜色 */
declare function matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
/** 单点找色 */
declare function findColor(hexColor: string, region?: RegionTuple, similarity?: number): PointPt | null;
/** 多点找色（同时支持 `[[dx, dy, "#RRGGBB"]]` 数组与 `"dx|dy|#RRGGBB,..."` 紧凑字符串） */
declare function findColors(
  firstHex: string,
  offsets: Array<[number, number, string]> | string,
  region?: RegionTuple,
  similarity?: number
): PointPt | null;
/** 查找目标颜色并立即拟人点击 */
declare function clickColor(hexColor: string, region?: RegionTuple, similarity?: number): boolean;

/** 生成 [min, max] 闭区间随机整数 */
declare function randInt(min: number, max: number): number;
/** 生成 [min, max) 随机浮点数 */
declare function randFloat(min: number, max: number): number;
/** 按概率返回 true（例如 `chance(0.15)` 表示 15% 触发概率） */
declare function chance(probability: number): boolean;
/** 随机拟人休眠 [minMs, maxMs] 毫秒（期间自动巡检弹窗守护器） */
declare function sleepRandom(minMs: number, maxMs?: number): void;
declare function waitRandom(minMs: number, maxMs?: number): void;
/** 一行注册全局弹窗后台自动点击清理器 */
declare function autoDismiss(buttonWords: string | string[]): void;
/** 同时输出日志并更新画中画 PiP 悬浮窗顶部状态标题 */
declare function status(message: string): void;
declare function toast(message: string): void;

/** TikTok 自动化专属高阶套件 */
interface TikTokSuite {
  /** 启动 TikTok（自动适配国际版 musically 与亚太版 Trill） */
  open(waitMs?: number): boolean;
  /** 强退 TikTok */
  kill(): boolean;
  /** 强退并重启 TikTok */
  restart(waitMs?: number): boolean;
  /** 拟人拇指上拨刷下一条视频 */
  next(): boolean;
  /** 拟人下滑回看上一条视频 */
  prev(): boolean;
  /** 在视频安全区随机位置拟人双击点赞 */
  like(): boolean;
  /** 随机拟人观看停留 [minSec, maxSec] 秒 */
  watch(minSec?: number, maxSec?: number): void;
  /** 直达指定 @username 博主主页 */
  openProfile(username: string): boolean;
  /** 一键开启海外系统与 TikTok 常见干扰弹窗后台守护 */
  autoGuard(extraWords?: string[]): void;
}

declare const tiktok: TikTokSuite;

// ============================================================================
// 二、底层核心引擎对象 (Low-Level Native Engine APIs)
// ============================================================================

interface UINodeObject {
  readonly uid: string;
  readonly type: string;
  readonly id: string;
  readonly label: string;
  readonly title: string;
  readonly text: string;
  readonly value: string;
  readonly bounds: RectPt;
  readonly depth: number;
  readonly visible: boolean;
  readonly enabled: boolean;
  readonly selected: boolean;
  readonly process: string;

  parent(): UINodeObject | null;
  children(): UINodeObject[];
  click(jitterPt?: number): boolean;
  longClick(durationMs?: number): boolean;
  performClick(): boolean;
  setText(text: string): boolean;
  ocr(): OCRItem[];
}

interface NodeSelector {
  type(elementType: string): NodeSelector;
  text(value: string): NodeSelector;
  textContains(substring: string): NodeSelector;
  textMatches(regexPattern: string): NodeSelector;
  id(identifier: string): NodeSelector;
  idContains(substring: string): NodeSelector;
  visible(isVisible: boolean): NodeSelector;
  includeOffscreen(): NodeSelector;
  enabled(isEnabled: boolean): NodeSelector;
  selected(isSelected: boolean): NodeSelector;
  boundsInside(x: number, y: number, width: number, height: number): NodeSelector;
  maxDepth(depth: number): NodeSelector;
  includeSystemAlerts(include: boolean): NodeSelector;

  findAll(): UINodeObject[];
  findOne(timeoutMs?: number, intervalMs?: number): UINodeObject | null;
  exists(): boolean;
  waitGone(timeoutMs: number, intervalMs?: number): boolean;
}

interface OCRItem {
  text: string;
  confidence: number;
  bounds: RectPt;
}

interface OCRAPI {
  recognize(region?: RegionTuple): OCRItem[];
  findText(substring: string, timeoutMs?: number, region?: RegionTuple): OCRItem | null;
  clickText(substring: string, timeoutMs?: number, region?: RegionTuple): boolean;
  setLang(langs: string | string[]): void;
}

interface ColorSearchOptions {
  region?: RegionTuple;
  similarity?: number;
  step?: number;
}

interface ImagesAPI {
  getColor(x: number, y: number): string;
  matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
  findColor(hexColor: string, options?: ColorSearchOptions): PointPt | null;
  findMultiColor(firstColor: string, offsets: Array<[number, number, string]>, options?: ColorSearchOptions): PointPt | null;
}

interface DeviceInfo {
  readonly model: string;
  readonly systemVersion: string;
  readonly width: number;
  readonly height: number;
  readonly scale: number;
  readonly pixelWidth: number;
  readonly pixelHeight: number;
  readonly pid: number;
  readonly driverActive: boolean;
}

interface GestureAPI {
  tap(x: number, y: number, durationMs?: number): boolean;
  tapNorm(nx: number, ny: number, durationMs?: number): boolean;
  longPress(x: number, y: number, durationMs?: number): boolean;
  swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
  swipeNorm(nx1: number, ny1: number, nx2: number, ny2: number, durationMs?: number): boolean;
  pressKey(key: "home" | "volumeUp" | "volumeDown" | "lock"): boolean;
  inputText(text: string): boolean;
}

interface AppAPI {
  launch(bundleId: string): boolean;
  terminate(bundleId: string): boolean;
  currentBundleId(): string;
  openURL(url: string): boolean;
}

interface WatcherAPI {
  register(name: string, selector: NodeSelector, handler: (el: UINodeObject) => void): void;
  unregister(name: string): void;
  clear(): void;
  checkNow(): number;
}

interface StorageAPI {
  get(key: string, defaultValue?: string): string | null;
  set(key: string, value: string): void;
  remove(key: string): void;
  clear(): void;
}

interface HttpResponse {
  status: number;
  ok: boolean;
  body: string;
  error?: string;
}

interface HttpAPI {
  get(url: string, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  postJSON(url: string, payload: any, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
}

interface PiPAPI {
  setStatus(statusText: string): void;
}

declare function node(): NodeSelector;
declare function log(...args: any[]): void;
declare function sleep(ms: number): void;
declare function isStopped(): boolean;

declare const device: DeviceInfo;
declare const gesture: GestureAPI;
declare const app: AppAPI;
declare const ocr: OCRAPI;
declare const images: ImagesAPI;
declare const watcher: WatcherAPI;
declare const storage: StorageAPI;
declare const http: HttpAPI;
declare const pip: PiPAPI;
