/**
 * iAutoJS v0.4.0 生产级全量 TypeScript 类型声明文件
 * 涵盖：
 * 1. 多态点击、索引点击、相对方位定位与 `withSnapshot` 锁帧极速批处理
 * 2. 纯 Accelerate (vDSP SIMD) 零体积毫秒级跨分辨率找小图 (`findImage` / `clickImage` / `waitImage`)
 * 3. 双档位 (`fast` / `accurate`) + 彩色字体提取二值化 Apple Vision OCR & 4 字节零损耗取色
 * 4. 苹果 7 (2GB RAM) 四重防杀后台 (`keepAlive`)、内存自愈 (`device.health()` / `gc()`)、省电护航 (`setPowerSave`) 与相册精准清理 (`cleanAlbum`)
 * 5. 自建云控服务器动态配置覆盖 (`defineConfig` / `cloud.*`)、验证码人工接管 (`requestHuman`) 与 TikTok 原生 DeepLink 秒跳套件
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
// 1. 锁帧极速批处理、节点树调优、多态点击与相对方位定位
// ============================================================================

/**
 * 锁定当前帧的原生无障碍节点树与屏幕图像快照：
 * 闭包 `fn` 内部连续多次调用 `exists()`、`findImage()`、`matchColor()` 只执行 1 次跨进程抓树与截屏（退出自动释放）！
 */
declare function withSnapshot<T>(fn: () => T): T;

interface TreeOptions {
  maxDepth?: number;
  maxNodes?: number;
  /** 限制单层容器最大序列化子节点数（默认 80，大幅加速 TikTok 超长评论/视频流抓树） */
  maxChildren?: number;
  includeSpringBoard?: boolean;
}
declare function setTreeOptions(options: TreeOptions): Required<TreeOptions>;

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

declare function findRightOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findLeftOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findBelow(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findAbove(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): UINodeObject | null;
declare function findNear(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector, maxDistPt?: number): UINodeObject | null;

declare function clickRightOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickLeftOf(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickBelow(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickAbove(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector): boolean;
declare function clickNear(anchor: string | NodeSelector | UINodeObject, filter?: string | NodeSelector, maxDistPt?: number): boolean;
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
declare function paste(text: string): boolean;
declare function paste(target: string | NodeSelector | UINodeObject, text: string): boolean;
declare function clearInput(target?: string | NodeSelector | UINodeObject): boolean;

// ============================================================================
// 4. 应用控制、系统相册导入与清理、苹果 7 保活护航、2FA TOTP 与代理出口 IP 自检
// ============================================================================

declare function openApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
declare function killApp(nameOrBundleId: BuiltinAppName): boolean;
declare function restartApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
declare function openLink(url: string, waitMs?: number): boolean;
declare function home(): boolean;
declare function lock(): boolean;
declare function vibrate(): void;

/** 将远程 http/https 视频或图片 URL、沙盒 data 相对路径或 Base64 保存至系统相册（自动记录 ID 供 cleanAlbum 清理） */
declare function saveToAlbum(urlOrDataPathOrBase64: string): boolean;
/** 精准删除脚本通过 saveToAlbum 导入的历史视频/图片，保留最近 keepLastN 个（默认 0 全清，防 16G/32G 苹果7爆存储） */
declare function cleanAlbum(keepLastN?: number): number;

interface DeviceHealthInfo {
  footprintMB: number;
  availableMB: number;
  totalRAMMB: number;
  isLowMemoryDevice: boolean;
  machine: string;
  battery: number;
  charging: boolean;
  thermalState: "nominal" | "fair" | "serious" | "critical" | string;
  powerSave: boolean;
}

/** 读取进程真实物理内存占用 (phys_footprint)、可用余量、电量与发热状态 */
declare function deviceHealth(): DeviceHealthInfo;
/** 开启/关闭挂机降亮度 (2%) 防发热省电模式 */
declare function setPowerSave(enabled: boolean): boolean;
/** 主动触发 JavaScriptCore 垃圾回收、清理视觉/节点缓存并将空闲物理内存页退还系统内核 */
declare function gc(): DeviceHealthInfo;
/** 控制后台防挂起保活：在苹果 7 上可传入 `{ audio: true, location: true }` 开启微幅混音 + 3km 基站双重防杀后台 */
declare function keepAlive(options?: boolean | { audio?: boolean; location?: boolean }): { ok: boolean; audio?: boolean; location?: boolean };

declare function totp(base32Secret: string): string;
declare function totpFresh(base32Secret: string, minRemainSec?: number): string;

interface IPCheckResult {
  ok: boolean;
  ip: string;
  country: string;
  region: string;
  city: string;
  isp: string;
}

declare function checkIP(timeoutMs?: number): IPCheckResult;
declare function ensureCountry(expectedCountryOrList: string | string[]): IPCheckResult;

// ============================================================================
// 5. Accelerate 毫秒级跨分辨率找图、截屏、增强 Vision OCR 与 4 字节零损耗找色
// ============================================================================

interface ImageMatchResult extends RectPt {
  /** 相似度得分 (0.0 ~ 1.0) */
  score: number;
  /** 命中的缩放系数 */
  scale: number;
}

interface ImageMatchOptions {
  /** 限定逻辑点搜索区域 [x, y, width, height]，大幅提速 */
  region?: RegionTuple;
  /** 相似度阈值，默认 0.82 */
  threshold?: number;
  /** 返回最多匹配个数（供 findAllImages 使用，默认 8） */
  limit?: number;
  /** 显式指定模板制作时的屏幕倍率（如 2 或 3；若文件名带 @2x/@3x 会自动识别） */
  templateScale?: number;
  /** 是否启用多尺度自适应匹配（默认 true，自动兼容 @2x 苹果7 与 @3x 6sP/16PM） */
  multiScale?: boolean;
}

/** 使用 Accelerate 硬件加速在屏幕上查找小图模板（支持 PNG 透明遮罩与跨 @2x/@3x 分辨率，耗时仅 2~7ms） */
declare function findImage(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult | null;
declare function findAllImages(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult[];
declare function existsImage(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): boolean;
declare function waitImage(templatePath: string, timeoutMs?: number, options?: ImageMatchOptions): ImageMatchResult | null;
/** 等待并拟人随机抖动点击屏幕上的小图图标 */
declare function clickImage(templatePath: string, timeoutMs?: number | ImageMatchOptions, options?: ImageMatchOptions): boolean;

interface ScreenshotSaveResult {
  ok: boolean;
  path?: string;
  fullPath?: string;
  widthPt?: number;
  heightPt?: number;
  scale?: number;
  bytes?: number;
  error?: string;
}
/** 截取全屏或指定 [x,y,w,h] 区域保存到沙盒 `Documents/data/<savePath>`（保存为 .png 可直接用作找图模板） */
declare function screenshot(savePath?: string, region?: RegionTuple, quality?: number): ScreenshotSaveResult;

interface OCROptions {
  region?: RegionTuple;
  /** "fast" 模式在 iPhone 7 (A10) 上提速 3~4 倍 */
  mode?: "fast" | "accurate";
  fast?: boolean;
  /** 可选目标文字颜色 "#RRGGBB"，开启后先做颜色提取二值化以消除复杂视频背景干扰 */
  color?: string;
  tolerance?: number;
}

declare function setOcrLang(langs: string | string[]): void;
declare function setOcrMode(mode: "fast" | "accurate"): void;
declare function ocrAll(regionOrOptions?: RegionTuple | OCROptions): OCRItem[];
declare function ocrFind(text: string, timeoutMs?: number, regionOrOptions?: RegionTuple | OCROptions): OCRItem | null;
declare function ocrClick(text: string, timeoutMs?: number, regionOrOptions?: RegionTuple | OCROptions): boolean;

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
// 6. 本地文件、二进制 Base64、账号队列、去重集合与 CSV 报表 (fs)
// ============================================================================

interface FileSystemSuite {
  exists(path: string): boolean;
  read(path: string): string | null;
  readBase64(path: string): string | null;
  write(path: string, content: string): boolean;
  writeBase64(path: string, base64Data: string): boolean;
  append(path: string, content: string): boolean;
  remove(path: string): boolean;
  list(subDir?: string): string[];

  readLines(path: string, preserveSpaces?: boolean): string[];
  writeLines(path: string, lines: string[]): boolean;
  appendLine(path: string, line: string): boolean;
  popLine(path: string): string | null;
  hasItem(path: string, item: string): boolean;
  addUnique(path: string, item: string): boolean;
  readJSON<T = any>(path: string, defaultValue?: T): T;
  writeJSON(path: string, data: any): boolean;
  appendCSV(path: string, row: Array<string | number | boolean>): boolean;
}

declare const fs: FileSystemSuite;

// ============================================================================
// 7. 嵌套模块化 require、云控协同、验证码人工接管与防死锁状态机
// ============================================================================

declare function require(modulePath: string): any;
declare function retry<T>(times: number, intervalMs: number, fn: (attempt: number) => T): T | false;
/** 自动按优先级合并：代码默认参数 -> 本机持久化配置 -> 云控服务器 task.start 动态下发参数 */
declare function defineConfig<T extends Record<string, any>>(defaults: T, namespace?: string): T;
declare function saveConfig(values: Record<string, any>, namespace?: string): void;

interface CloudSuite {
  config(): Record<string, any>;
  report(eventName: string, payload?: Record<string, any>): boolean;
  requestHuman(reason?: string | { reason?: string; timeoutMs?: number }, timeoutMs?: number): boolean;
}
declare const cloud: CloudSuite;
/** 遇到滑块验证码或风控页时原地挂起脚本并推送截图通知中控人工处理，收到恢复信号后返回 true 继续执行 */
declare function requestHuman(reason?: string | { reason?: string; timeoutMs?: number }, timeoutMs?: number): boolean;
/** 向自建云控服务器实时上报结构化业务指标（如采集数据、发布成功计数） */
declare function reportCloud(eventName: string, payload?: Record<string, any>): boolean;

interface FlowRule {
  name?: string;
  when: string | NodeSelector | (() => any);
  action: (matched: any, step: number) => void | "DONE" | "STOP";
}

interface FlowOptions {
  maxSteps?: number;
  intervalMs?: number;
  stuckTimeoutMs?: number;
  onStuck?: () => void | "STOP";
}

declare function runFlow(rules: FlowRule[], options?: FlowOptions): boolean;

declare function randInt(min: number, max: number): number;
declare function randFloat(min: number, max: number): number;
declare function chance(probability: number): boolean;
declare function sleepRandom(minMs: number, maxMs?: number): void;
declare function waitRandom(minMs: number, maxMs?: number): void;
declare function randomChoice<T>(items: T[]): T | undefined;
declare function randomString(length?: number, charset?: string): string;
declare function spintax(template: string): string;
declare function autoDismiss(buttonWords: string | string[]): void;
declare function status(message: string): void;
declare function toast(message: string): void;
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
  /** 优先通过原生 URL Scheme 秒跳指定主页（支持数字 UID 或 @username） */
  jumpProfile(usernameOrUid: string): boolean;
  /** 通过原生 URL Scheme 秒跳指定视频详情页 */
  jumpVideo(videoId: string): boolean;
  /** 秒跳指定话题标签页 */
  jumpTag(hashtag: string): boolean;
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
  recognize(regionOrOptions?: RegionTuple | OCROptions): OCRItem[];
  findText(substring: string, timeoutMs?: number, regionOrOptions?: RegionTuple | OCROptions): OCRItem | null;
  clickText(substring: string, timeoutMs?: number, regionOrOptions?: RegionTuple | OCROptions): boolean;
  setLang(langs: string | string[]): void;
  setMode(mode: "fast" | "accurate"): void;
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
  findImage(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult | null;
  findAllImages(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult[];
  screenshot(savePath?: string, region?: RegionTuple, quality?: number): ScreenshotSaveResult;
}

interface DeviceInfo {
  readonly model: string;
  readonly name: string;
  readonly machine: string;
  readonly systemVersion: string;
  readonly iosMajorVersion: number;
  readonly totalRAMMB: number;
  readonly isLowMemoryDevice: boolean;
  readonly width: number;
  readonly height: number;
  readonly scale: number;
  readonly pixelWidth: number;
  readonly pixelHeight: number;
  readonly pid: number;
  readonly driverActive: boolean;

  health(): DeviceHealthInfo;
  setPowerSave(enabled: boolean): boolean;
  gc(): DeviceHealthInfo;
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
