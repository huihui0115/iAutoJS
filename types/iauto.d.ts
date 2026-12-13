/**
 * iAutoJS v0.3.0 生产级全量 TypeScript 类型声明文件
 * 涵盖：多态点击、相对方位定位、剪贴板/秒粘贴/清空输入、系统相册导入(视频/图片)、
 *       2FA TOTP 动态码、代理出口 IP 国别自检、fs 账号队列与 CSV 报表、require 模块化、
 *       防死锁状态机 runFlow、Spintax 话术生成与 TikTok 专属高阶套件。
 */

interface RectPt {
  x: number;
  y: number;
  width: number;
  height: number;
  centerX: number;
  centerY: number;
}

interface PointPt {
  x: number;
  y: number;
}

type RegionTuple = [number, number, number, number];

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
// 1. 点击、索引点击与相对方位定位
// ============================================================================

declare function click(x: number, y: number): boolean;
declare function click(target: string | NodeSelector | UINodeObject, timeoutMs?: number): boolean;
declare function clickExact(text: string, timeoutMs?: number): boolean;
declare function clickId(id: string, timeoutMs?: number): boolean;
/** 点击第 index 个匹配元素（支持负数，如 -1 表示最后一个） */
declare function clickAt(target: string | NodeSelector, index: number, timeoutMs?: number): boolean;
declare function clickIf(target: string | NodeSelector): boolean;
declare function clickAny(targets: string[]): boolean;
/** 原生节点树 + Apple Vision OCR 双擎兜底点击 */
declare function smartClick(text: string, timeoutMs?: number): boolean;
declare function longClick(x: number, y: number, durationMs?: number): boolean;
declare function longClick(target: string | NodeSelector | UINodeObject, durationMs?: number): boolean;
declare function doubleTap(x?: number, y?: number): boolean;

/** 查找锚点元素右侧最近的匹配节点（例如同行按钮） */
declare function findRightOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findLeftOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findBelow(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findAbove(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findNear(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector, maxDistPt?: number): UINodeObject | null;

/** 点击锚点右侧的控件（如 `clickRightOf("@john", "Follow")`） */
declare function clickRightOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickLeftOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickBelow(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickAbove(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickNear(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector, maxDistPt?: number): boolean;
/** 读取锚点正下方节点的文字（如 `readBelow("Followers")` 读取粉丝数） */
declare function readBelow(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): string;
declare function readRightOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): string;

// ============================================================================
// 2. 等待、判断与文本批量提取
// ============================================================================

declare function wait(target: string | NodeSelector, timeoutMs?: number): UINodeObject | null;
declare function waitExact(text: string, timeoutMs?: number): UINodeObject | null;
declare function waitId(id: string, timeoutMs?: number): UINodeObject | null;
declare function waitAny(targets: string[], timeoutMs?: number): string | null;
declare function waitAll(targets: string[], timeoutMs?: number): boolean;
declare function waitGone(target: string | NodeSelector, timeoutMs?: number): boolean;
declare function exists(target: string | NodeSelector): boolean;
declare function existsId(id: string): boolean;
declare function countNodes(target: string | NodeSelector): number;
/** 提取当前屏幕或指定选择器下所有去重后的可见文本数组 */
declare function findAllTexts(target?: string | NodeSelector): string[];
declare function readText(target: string | NodeSelector, timeoutMs?: number): string;

// ============================================================================
// 3. 滑动、翻页、剪贴板粘贴与输入框清空
// ============================================================================

declare function swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
declare function swipeUp(ratio?: number, durationMs?: number): boolean;
declare function swipeDown(ratio?: number, durationMs?: number): boolean;
declare function swipeLeft(ratio?: number, durationMs?: number): boolean;
declare function swipeRight(ratio?: number, durationMs?: number): boolean;
declare function back(): boolean;
declare function nextVideo(): boolean;
declare function prevVideo(): boolean;
declare function scrollWait(target: string | NodeSelector, maxSwipes?: number): UINodeObject | null;
declare function scrollClick(target: string | NodeSelector, maxSwipes?: number): boolean;

declare function input(text: string): boolean;
declare function input(target: string | NodeSelector, text: string): boolean;
declare function getClipboard(): string;
declare function setClipboard(text: string): boolean;
/** 剪贴板极速粘贴（失败自动降级为键盘输入） */
declare function paste(text: string): boolean;
declare function paste(target: string | NodeSelector | UINodeObject, text: string): boolean;
/** 清空输入框原有内容（优先点击 Clear text 叉号，兜底发送退格） */
declare function clearInput(target?: string | NodeSelector | UINodeObject): boolean;

// ============================================================================
// 4. 应用控制、系统相册导入、2FA TOTP 与代理出口 IP 纯净度自检
// ============================================================================

declare function openApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
declare function killApp(nameOrBundleId: BuiltinAppName): boolean;
declare function restartApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
declare function openLink(url: string, waitMs?: number): boolean;
declare function home(): boolean;
declare function lock(): boolean;
declare function vibrate(): void;

/** 将远程 http/https 视频或图片 URL、沙盒 data 相对路径或 Base64 保存至 iPhone 系统相册 */
declare function saveToAlbum(urlOrDataPathOrBase64: string): boolean;

/** 计算 RFC 6238 6位谷歌动态验证码 (2FA TOTP) */
declare function totp(base32Secret: string): string;
/** 防过期版 2FA 动态码：若当前周期剩余不足 minRemainSec 秒（默认4秒），自动等待刷新后再返回新码 */
declare function totpFresh(base32Secret: string, minRemainSec?: number): string;

interface IPCheckResult {
  ok: boolean;
  ip: string;
  country: string;
  region: string;
  city: string;
  isp: string;
}

/** 多源自动容灾检测当前手机出口 IP 与国家代码（如 "US"、"GB"、"JP"） */
declare function checkIP(timeoutMs?: number): IPCheckResult;
/** 断言当前代理出口国家匹配（如 `ensureCountry("US")`），不匹配立即震动告警并终止脚本以保护 TikTok 账号 */
declare function ensureCountry(expectedCountryOrList: string | string[]): IPCheckResult;

// ============================================================================
// 5. 免释放 Vision OCR 与图色查找
// ============================================================================

declare function setOcrLang(langs: string | string[]): void;
declare function ocrAll(region?: RegionTuple): OCRItem[];
declare function ocrFind(text: string, timeoutMs?: number, region?: RegionTuple): OCRItem | null;
declare function ocrClick(text: string, timeoutMs?: number, region?: RegionTuple): boolean;

declare function getColor(x: number, y: number): string;
declare function matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
declare function findColor(hexColor: string, region?: RegionTuple, similarity?: number): PointPt | null;
declare function findColors(
  firstHex: string,
  offsets: Array<[number, number, string]> | string,
  region?: RegionTuple,
  similarity?: number
): PointPt | null;
declare function clickColor(hexColor: string, region?: RegionTuple, similarity?: number): boolean;

// ============================================================================
// 6. 本地文件、账号队列、去重集合与 CSV 采集报表 (fs)
// ============================================================================

interface FileSystemSuite {
  exists(path: string): boolean;
  read(path: string): string | null;
  write(path: string, content: string): boolean;
  append(path: string, content: string): boolean;
  remove(path: string): boolean;
  list(subDir?: string): string[];

  readLines(path: string): string[];
  writeLines(path: string, lines: string[]): boolean;
  appendLine(path: string, line: string): boolean;
  /** 原子弹出文件首行并保存剩余行（用于批量账号登录或话术轮询） */
  popLine(path: string): string | null;
  /** 检查某条记录（如 @username）是否已存在于去重文件中 */
  hasItem(path: string, item: string): boolean;
  /** 若记录未存在则追加写入并返回 true；已存在返回 false（防重复关注/私信） */
  addUnique(path: string, item: string): boolean;
  readJSON<T = any>(path: string, defaultValue?: T): T;
  writeJSON(path: string, data: any): boolean;
  /** 追加一行 CSV 数据（自动处理逗号与引号转义） */
  appendCSV(path: string, row: Array<string | number | boolean>): boolean;
}

declare const fs: FileSystemSuite;

// ============================================================================
// 7. 模块化 require、防死锁状态机 runFlow、Spintax 话术与配置
// ============================================================================

declare function require(modulePath: string): any;
declare function retry<T>(times: number, intervalMs: number, fn: (attempt: number) => T): T | false;
declare function defineConfig<T extends Record<string, any>>(defaults: T, namespace?: string): T;
declare function saveConfig(values: Record<string, any>, namespace?: string): void;

interface FlowRule {
  name?: string;
  when: string | NodeSelector | (() => any);
  action: (matched: any, step: number) => void | "DONE" | "STOP";
}

interface FlowOptions {
  maxSteps?: number;
  intervalMs?: number;
  /** 超过该毫秒数未命中任何状态规则时自动触发 onStuck 自愈回调（默认 45000ms） */
  stuckTimeoutMs?: number;
  onStuck?: () => void | "STOP";
}

/** 运行防死锁状态机（支持卡死超时自动重启 App 自愈） */
declare function runFlow(rules: FlowRule[], options?: FlowOptions): boolean;

declare function randInt(min: number, max: number): number;
declare function randFloat(min: number, max: number): number;
declare function chance(probability: number): boolean;
declare function sleepRandom(minMs: number, maxMs?: number): void;
declare function waitRandom(minMs: number, maxMs?: number): void;
declare function randomChoice<T>(items: T[]): T | undefined;
declare function randomString(length?: number, charset?: string): string;
/** 随机展开 Spintax 话术模板，如 `spintax("{Great|Nice} {video|post}! {🔥|❤️}")` */
declare function spintax(template: string): string;
declare function autoDismiss(buttonWords: string | string[]): void;
declare function status(message: string): void;
declare function toast(message: string): void;
/** 震动告警、更新悬浮窗并立即终止当前脚本 */
declare function abort(reason?: string): never;

interface TikTokSuite {
  open(waitMs?: number): boolean;
  kill(): boolean;
  restart(waitMs?: number): boolean;
  next(): boolean;
  prev(): boolean;
  like(): boolean;
  watch(minSec?: number, maxSec?: number): void;
  openProfile(username: string): boolean;
  /** 自动打开当前视频评论区并发送 Spintax 随机评论话术 */
  comment(spintaxOrText: string): boolean;
  autoGuard(extraWords?: string[]): void;
}

declare const tiktok: TikTokSuite;

// ============================================================================
// 8. 底层核心原生引擎接口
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
