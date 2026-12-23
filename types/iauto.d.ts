/**
 * iAutoJS v1.0.1 生产级全量 TypeScript 类型声明文件
 * 涵盖：
 * 1. 多文件加密工程 `require` / 手机动态参数界面 `ui.getConfig()` / 真·原生独立 VM 多线程 `threads.*`
 * 2. 毫秒级 VPN 检测与双通道一键开关 (`isVpnActive` / `vpnOn` / `vpnOff` / `resetCellularIP`)
 * 3. 30 秒防黑屏卡死页面变化检测 (`waitPageChange` / `capturePageFingerprint` / `hasPageChangedSince`)
 * 4. 防风控范围随机点击 (`clickRandom` / `clickImageRandom`) 与自定义轨迹过滑块 (`swipePath` / `dragSlider`)
 * 5. 应用控制 (`startApp` / `stopApp` / `clearRecentApps` / `currentApp`)、相册分项存取与一键全清 (`saveImageToAlbum` / `saveVideoToAlbum` / `clearAllPhotos` / `modifyFileMD5`)
 * 6. 跨 App 手机弹窗 `toast`、原生对话框 (`alert` / `confirm` / `prompt`)、机型识别 (`getDeviceModel`) 与二维码扫描 (`scanQRCode`)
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
type RegionInput = RegionTuple | { x: number; y: number; width: number; height: number };
type TrajectoryPoint = [number, number] | [number, number, number] | (PointPt & { pauseMs?: number });

/** 内置海外与常用 iOS 应用简称 -> Bundle ID 映射表 */
declare const APP_MAP: Record<string, string | string[]>;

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
// 1. 锁帧极速批处理、防风控范围随机点击、多态点击与相对方位定位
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

/** 多参数对象字面量节点选择器（支持在 Web Studio 中自由勾选任意组合） */
interface NodeCriteria {
  type?: string;
  id?: string;
  idContains?: string;
  text?: string;
  textContains?: string;
  textMatches?: string;
  label?: string;
  labelContains?: string;
  title?: string;
  titleContains?: string;
  value?: string;
  valueContains?: string;
  enabled?: boolean;
  visible?: boolean;
  selected?: boolean;
  depth?: number;
  process?: string;
  /** 限定控件所在大致区域：原生支持 0~1 跨机型归一化屏幕比例 [rx, ry, rw, rh] 或逻辑 pt [x, y, w, h]，带 5pt 边缘容差防图标微移漏判，且局部范围运行期自动走极速局部探测通道 */
  region?: RegionTuple;
  boundsInside?: RegionTuple;
  index?: number;
  maxDepth?: number;
  includeOffscreen?: boolean;
}

type NodeTarget = string | NodeCriteria | NodeSelector | UINodeObject;

declare function click(x: number, y: number): boolean;
declare function click(target: NodeTarget, timeoutMs?: number): boolean;
/** 在目标节点的有效矩形范围内均匀随机生成落点并点击（防固定中心坐标风控，paddingRatio 默认 0.18 避开边缘） */
declare function clickRandom(target: NodeTarget, timeoutMs?: number, paddingRatio?: number): boolean;
declare function clickRandom(target: NodeTarget, paddingRatio: number): boolean;

interface HumanTapOptions extends ImageMatchOptions {
  timeoutMs?: number;
  durationMs?: number;
  jitter?: number;
  paddingRatio?: number;
}
/** 生物拟人点击：采用二维截断高斯正态分布聚焦元素中心甜点区 + 随机按压微时长 (38~86ms)，通吃坐标、节点选择器与 .png 小图 */
declare function humanTap(x: number, y: number, options?: HumanTapOptions): boolean;
declare function humanTap(target: NodeTarget | [number, number], timeoutOrOptions?: number | HumanTapOptions, options?: HumanTapOptions): boolean;
declare function clickExact(text: string, timeoutMs?: number): boolean;
declare function clickId(id: string, timeoutMs?: number): boolean;
/** 点击第 index 个匹配元素（支持负数，如 -1 表示最后一个） */
declare function clickAt(target: string | NodeCriteria | NodeSelector, index: number, timeoutMs?: number): boolean;
declare function clickIf(target: string | NodeCriteria | NodeSelector): boolean;
declare function clickAny(targets: string[]): boolean;
/** 原生节点树 + Apple Vision OCR 双擎兜底点击 */
declare function smartClick(text: string, timeoutMs?: number): boolean;
declare function longClick(x: number, y: number, durationMs?: number): boolean;
declare function longClick(target: NodeTarget, durationMs?: number): boolean;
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
// 2. 等待、判断、30秒防卡死页面变化检测与文本提取
// ============================================================================

declare function wait(target: string | NodeCriteria | NodeSelector, timeoutMs?: number): UINodeObject | null;
declare function waitExact(text: string, timeoutMs?: number): UINodeObject | null;
declare function waitId(id: string, timeoutMs?: number): UINodeObject | null;
declare function waitAny(targets: string[], timeoutMs?: number): string | null;
declare function waitAll(targets: string[], timeoutMs?: number): boolean;
declare function waitGone(target: string | NodeCriteria | NodeSelector, timeoutMs?: number): boolean;
declare function exists(target: string | NodeCriteria | NodeSelector): boolean;
declare function existsId(id: string): boolean;
declare function countNodes(target: string | NodeCriteria | NodeSelector): number;
declare function findAllTexts(target?: string | NodeCriteria | NodeSelector): string[];
declare function readText(target: string | NodeCriteria | NodeSelector, timeoutMs?: number): string;

interface PageFingerprint {
  ts: number;
  app: string;
  nodeCount: number;
  nodeHash: string;
  visualHash: string;
}
/** 采集当前页面指纹（自动剔除顶部 48pt 状态栏时间电量，融合原生节点结构哈希 + 16x16 中心画面感知哈希） */
declare function capturePageFingerprint(): PageFingerprint;
/** 比对当前页面相比之前记录的指纹 `prevFp` 是否发生了变化 */
declare function hasPageChangedSince(prevFp: PageFingerprint): boolean;
/** 基于动作前预先采集的基准指纹 `baseFp`，等待指定时长内页面发生变化（有变化立即返回 true，超时无变化返回 false） */
declare function waitPageChangeSince(baseFp: PageFingerprint, timeoutMs?: number): boolean;
/** 观察指定时长（默认 30000ms = 30秒）内当前页面是否有变化：有变化立即返回 true；一直冻死无变化返回 false */
declare function waitPageChange(timeoutMs?: number): boolean;

// ============================================================================
// 3. 滑动、过滑块多点轨迹、翻页、剪贴板粘贴与输入框清空
// ============================================================================

interface HumanSwipeOptions {
  durationMs?: number;
  curvature?: number;
  curveSide?: -1 | 1;
  steps?: number;
  jitter?: number;
  holdEndMs?: number;
}
declare function swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
/** 三阶贝塞尔拇指弧线拟人滑动：自动注入自然生理弧度 + Ease-Out 起手加速收尾阻尼采样 + 微米级生理手抖 */
declare function humanSwipe(x1: number, y1: number, x2: number, y2: number, optionsOrDurationMs?: number | HumanSwipeOptions): boolean;
/** 按自定义多点连续轨迹平滑拖动（支持 [x, y] 或带悬停毫秒数的 [x, y, pauseMs]），专用于过拼图滑块验证码或复杂悬停手势 */
declare function swipePath(points: TrajectoryPoint[], durationMs?: number): boolean;
/** 并发多指触控轨迹（最多 5 指） */
declare function multiTouch(paths: Array<Array<[number, number]>>, durationMs?: number): boolean;
/** 免 Root 双指捏合缩小 */
declare function pinchIn(scale?: number, opts?: { x?: number; y?: number; span?: number; durationMs?: number }): boolean;
/** 免 Root 双指撑开放大 */
declare function pinchOut(scale?: number, opts?: { x?: number; y?: number; baseSpan?: number; durationMs?: number }): boolean;
/** 动态调节原生驱动快照参数（对齐 Appium updateSettings） */
declare function setDriverSettings(opts?: { maxDepth?: number; snapshotMaxDepth?: number; maxNodes?: number; maxChildren?: number; includeSpringBoard?: boolean; waitForQuiescence?: boolean; snapshotTimeoutMs?: number }): Record<string, any>;
/** 内存级裁切当前屏幕或沙盒图片并保存为 PNG */
declare function cropImage(srcPathOrNull: string | null, x: number, y: number, w: number, h: number, savePath?: string): { ok: boolean; path?: string; width?: number; height?: number; bytes?: number; error?: string };
declare function cropImage(x: number, y: number, w: number, h: number, savePath?: string): { ok: boolean; path?: string; width?: number; height?: number; bytes?: number; error?: string };
/** 拟人变速微抖动拖动滑块（自动带轻微 Y 轴真人手抖与末端微回拉） */
declare function dragSlider(startX: number, startY: number, distanceX: number, durationMs?: number): boolean;
declare function swipeUp(ratio?: number, durationMs?: number): boolean;
declare function swipeDown(ratio?: number, durationMs?: number): boolean;
declare function swipeLeft(ratio?: number, durationMs?: number): boolean;
declare function swipeRight(ratio?: number, durationMs?: number): boolean;
declare function back(): boolean;
declare function nextVideo(): boolean;
declare function prevVideo(): boolean;
declare function scrollWait(target: string | NodeCriteria | NodeSelector, maxSwipes?: number): UINodeObject | null;
declare function scrollClick(target: string | NodeCriteria | NodeSelector, maxSwipes?: number): boolean;

declare function input(text: string): boolean;
declare function input(target: string | NodeCriteria | NodeSelector, text: string): boolean;

interface HumanTypeOptions {
  timeoutMs?: number;
  minDelayMs?: number;
  maxDelayMs?: number;
  spintax?: boolean;
}
/** 生物拟人节奏分段打字（规避评论框/私信框粘贴剪贴板风控，自动支持 spintax 展开与 Emoji 安全输入） */
declare function humanType(text: string, options?: HumanTypeOptions): boolean;
declare function humanType(target: NodeTarget, text: string, options?: HumanTypeOptions): boolean;
declare function getClipboard(): string;
declare function setClipboard(text: string): boolean;
declare function paste(text: string): boolean;
declare function paste(target: string | NodeSelector | UINodeObject, text: string): boolean;
declare function clearInput(target?: string | NodeSelector | UINodeObject): boolean;

// ============================================================================
// 4. 应用控制、清理后台卡片、VPN 开关与检测、相册分项存取/全清、机型与保活
// ============================================================================

/** 启动指定 APP（支持内置别名如 "tiktok" / "shadowrocket" 或任意标准 Bundle ID） */
declare function startApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
declare function openApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
/** 强制停止关闭指定 APP */
declare function stopApp(nameOrBundleId: BuiltinAppName): boolean;
declare function killApp(nameOrBundleId: BuiltinAppName): boolean;
declare function restartApp(nameOrBundleId: BuiltinAppName, waitMs?: number): boolean;
/** 检测并返回当前前台页面所属 APP 的标准包名（如 "com.zhiliaoapp.musically"） */
declare function currentApp(): string;
declare function currentAppInfo(): { bundleId: string; name: string; pid: number };
/** 呼出 iOS 多任务后台卡片并逐个上滑清理（自动区分苹果 7 双击 Home 键与全面屏底部悬停，且自动跳过 iAutoJS 自身绝不误杀自己） */
declare function clearRecentApps(maxCount?: number): number;

declare function openLink(url: string, waitMs?: number): boolean;
declare function home(): boolean;
declare function lock(): boolean;
declare function vibrate(): void;

/** 毫秒级检测当前手机 VPN 是否处于已连接状态 */
declare function isVpnActive(): boolean;
declare function getVpnInfo(): { active: boolean; interfaces: string[]; loopbackActive: boolean };

interface VpnToggleOptions {
  /** "auto" (默认优先小火箭协议秒切，兜底系统设置 VPN 开关) | "shadowrocket" | "settings" */
  via?: "auto" | "shadowrocket" | "settings";
  /** 切换完成后自动切回的应用名或包名（默认自动切回原业务 App，传 false 则停留在设置页） */
  returnApp?: BuiltinAppName | false;
}
/** 一键开启手机 VPN 并复核连接状态 */
declare function vpnOn(options?: VpnToggleOptions): boolean;
/** 一键关闭手机 VPN 并复核断开状态 */
declare function vpnOff(options?: VpnToggleOptions): boolean;
declare function setVpn(enable: boolean, options?: VpnToggleOptions): boolean;
/** 4G/5G 流量卡自动开关飞行模式切换基站出口 IP */
declare function resetCellularIP(offSeconds?: number): boolean;

/** 将图片存入系统相册（支持包内 images/ 相对路径、沙盒 data/ 路径、http/https URL 或 Base64） */
declare function saveImageToAlbum(imagePathOrUrlOrBase64: string): boolean;
/** 将视频存入系统相册（支持本地路径或 http/https 视频直链流式下载入库） */
declare function saveVideoToAlbum(videoPathOrUrl: string, timeoutSec?: number): boolean;
/** 通用媒体存入系统相册 */
declare function saveToAlbum(urlOrDataPathOrBase64: string): boolean;
/** 精准清理脚本导入的历史相册素材，保留最近 keepLastN 个 */
declare function cleanAlbum(keepLastN?: number): number;
/** 一键删除系统相册中的【全部照片与视频】（后台自动点击 iOS 系统弹出的删除确认弹窗，返回删除数量） */
declare function clearAllPhotos(): number;
/** 微改沙盒媒体文件尾部随机盐以改变文件 MD5（矩阵防搬运查重），返回新 MD5 字符串 */
declare function modifyFileMD5(dataFilePath: string): string;

interface DeviceHealthInfo {
  footprintMB: number;
  availableMB: number;
  totalRAMMB: number;
  freeDiskMB: number;
  isLowMemoryDevice: boolean;
  machine: string;
  modelName: string;
  battery: number;
  charging: boolean;
  thermalState: "nominal" | "fair" | "serious" | "critical" | string;
  powerSave: boolean;
}

/** 获取当前手机直观真实型号名称（如 "iPhone 7"、"iPhone 6s Plus"、"iPhone 16 Pro Max"） */
declare function getDeviceModel(): string;
/** 获取当前手机剩余可用磁盘存储空间 (MB) */
declare function freeDiskMB(): number;
declare function deviceHealth(): DeviceHealthInfo;
declare function setPowerSave(enabled: boolean): boolean;
declare function setBrightness(value: number): boolean;
declare function getBrightness(): number;
declare function keepScreenOn(enabled?: boolean): boolean;
declare function muteDevice(): boolean;
declare function gc(): DeviceHealthInfo;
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
// 5. Accelerate 找图与范围随机点击、二维码扫描、截屏、OCR 与找色
// ============================================================================

interface ImageMatchResult extends RectPt {
  score: number;
  scale: number;
}

interface ImageMatchOptions {
  region?: RegionInput;
  threshold?: number;
  similarity?: number;
  limit?: number;
  maxResults?: number;
  templateScale?: number;
  multiScale?: boolean;
  /** 供 clickImageRandom 使用的边缘安全内缩比例（默认 0.18） */
  paddingRatio?: number;
}

declare function findImage(templatePath: string, options?: ImageMatchOptions | RegionInput | number): ImageMatchResult | null;
declare function findAllImages(templatePath: string, options?: ImageMatchOptions | RegionInput | number): ImageMatchResult[];
declare function existsImage(templatePath: string, options?: ImageMatchOptions | RegionInput | number): boolean;
declare function waitImage(templatePath: string, timeoutMs?: number | ImageMatchOptions, options?: ImageMatchOptions): ImageMatchResult | null;
declare function clickImage(templatePath: string, timeoutMs?: number | ImageMatchOptions, options?: ImageMatchOptions): boolean;
/** 找到小图后，在该图片的有效矩形区域内随机生成落点点击（防风控检测） */
declare function clickImageRandom(templatePath: string, timeoutMs?: number | ImageMatchOptions, options?: ImageMatchOptions): boolean;
/** 原生识别当前屏幕（或指定区域）内的二维码/条形码内容 */
declare function scanQRCode(region?: RegionInput): string | null;

interface QRCodeGenerateOptions {
  path?: string;
  size?: number;
  saveToAlbum?: boolean;
}
interface QRCodeGenerateResult {
  ok: boolean;
  path?: string;
  fullPath?: string;
  width?: number;
  height?: number;
  bytes?: number;
  savedToAlbum?: boolean;
  error?: string;
}
/** 原生生成高清二维码 PNG 并保存到沙盒 data/（可选 saveToAlbum: true 一键同步存入系统相册） */
declare function generateQRCode(text: string, pathOrOptions?: string | QRCodeGenerateOptions): QRCodeGenerateResult;

interface SliderGapOptions {
  region?: RegionInput;
  skipLeftRatio?: number;
  boxSize?: number;
}
interface SliderGapResult {
  x: number;
  y: number;
  gapLeftX: number;
  gapTopY: number;
  boxWidth: number;
  boxHeight: number;
  regionOriginX: number;
  offsetFromRegionLeft: number;
  score: number;
  confidence: number;
}
/** 基于 Sobel 凹槽边缘与暗影对比度，5~10ms 原生定位拼图滑块验证码缺口坐标 */
declare function findSliderGap(regionOrOptions?: RegionInput | SliderGapOptions): SliderGapResult | null;

interface SolveSliderOptions extends SliderGapOptions {
  retries?: number;
  offsetX?: number;
  puzzleOffsetLeftPt?: number;
  fallbackHuman?: boolean;
  reason?: string;
  humanTimeoutMs?: number;
}
interface SolveSliderResult {
  ok: boolean;
  method: "auto" | "human";
  distance?: number;
  attempts: number;
  gap?: SliderGapResult;
}
/** 一键全自动拟人过拼图滑块验证码（自动测距 + 过冲微回拉轨迹 + 失败自动呼叫云控大屏人工代滑） */
declare function solveSlider(
  sliderTarget: NodeTarget | [number, number] | { x: number; y: number; width?: number },
  puzzleRegion?: RegionInput | SliderGapOptions | null,
  options?: SolveSliderOptions
): SolveSliderResult;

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
declare function screenshot(savePath?: string, region?: RegionInput, quality?: number): ScreenshotSaveResult;

interface OCROptions {
  region?: RegionInput;
  mode?: "fast" | "accurate";
  fast?: boolean;
  color?: string;
  tolerance?: number;
}

declare function setOcrLang(langs: string | string[]): void;
declare function setOcrMode(mode: "fast" | "accurate"): void;
declare function ocrAll(regionOrOptions?: RegionInput | OCROptions): OCRItem[];
declare function ocrFind(text: string, timeoutMs?: number, regionOrOptions?: RegionInput | OCROptions): OCRItem | null;
declare function ocrClick(text: string, timeoutMs?: number, regionOrOptions?: RegionInput | OCROptions): boolean;

declare function getColor(x: number, y: number): string;
/** 比对单点颜色（支持 "#RRGGBB" 或带独立三通道偏色 "#RRGGBB-#DRDGDB"） */
declare function matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
declare function findColor(hexColor: string, region?: RegionInput | null, similarity?: number): PointPt | null;
declare function findColors(
  firstHex: string,
  offsets: Array<[number, number, string]> | string,
  region?: RegionInput | null,
  similarity?: number
): PointPt | null;
declare function clickColor(hexColor: string, region?: RegionInput | null, similarity?: number): boolean;
/** 多点找色并自动点击命中位置（支持 "#RRGGBB-#DRDGDB" 偏色语法，offsets 格式如 `"12|4|#FFFFFF,-8|10|#161823-101010"`） */
declare function clickColors(
  firstHex: string,
  offsets: Array<[number, number, string]> | string,
  region?: RegionInput | null,
  similarity?: number
): boolean;

// ============================================================================
// 6. 本地文件、账号队列、去重集合与加密哈希套件 (fs & crypto)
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

interface CryptoSuite {
  md5(text: string): string;
  sha1(text: string): string;
  sha256(text: string): string;
  sha512(text: string): string;
  /** 统一哈希摘要入口，alg 支持 "md5" | "sha1" | "sha256" | "sha512" */
  hash(alg: "md5" | "sha1" | "sha256" | "sha512" | string, text: string): string;
  digest(alg: "md5" | "sha1" | "sha256" | "sha512" | string, text: string): string;
  hmacSHA256(message: string, secretKey: string): string;
  base64Encode(text: string): string;
  base64Decode(base64Text: string): string;
}
declare const crypto: CryptoSuite;

// ============================================================================
// 7. 多文件工程 require、动态 UI 参数 `ui.*`、真原生多线程 `threads.*`、延迟计时与手机弹窗
// ============================================================================

declare function require(modulePath: string): any;

interface LicenseStatusInfo {
  licensed: boolean;
  requireLicense?: boolean;
  mode: "free" | "online" | "offline_grace";
  planName?: string;
  expiresAt?: string;
  remainingHours?: number;
}

interface UISuite {
  /** 读取用户在手机端动态 UI 2.0 参数界面（含多标签 tabs / slider / segmented / multiselect）上填写保存的全部配置项 */
  getConfig<T extends Record<string, any> = Record<string, any>>(defaults?: T): T;
  /** 读取单个 UI 配置字段 */
  get<T = any>(key: string, defaultValue?: T): T;
  /** 读取当前加密脚本包的商业授权卡密状态与剩余有效时长 */
  getLicense(): LicenseStatusInfo;
}
declare const ui: UISuite;

interface ThreadHandle {
  readonly id: number;
  /** 查看该子线程是否仍在运行 */
  isAlive(): boolean;
  /** 向该子线程发送中断停止信号 */
  interrupt(): void;
  stop(): void;
  /** 等待子线程执行结束（可选超时毫秒数） */
  join(timeoutMs?: number): boolean;
}

interface ThreadsSuite {
  /**
   * 在独立的原生后台线程与独立 JS 虚拟机中并行运行函数 `fn`（主脚本停止时所有子线程自动安全销毁）。
   * 注意：子线程不共享主线程闭包变量，请通过第二参数 `initData` 显式传参（或在子线程内读取 `globalThis.__threadData` / `threads.getShared()`）。
   */
  start<T = any>(fn: (data: T) => void, initData?: T): ThreadHandle | null;
  /** 线程安全地写入跨线程共享变量（自动支持对象/数组/布尔/数字 JSON 序列化） */
  setShared(key: string, value: any): void;
  /** 线程安全地读取跨线程共享变量 */
  getShared<T = any>(key: string, defaultValue?: T): T;
  clearShared(): void;
  /** 停止当前派生的所有后台子线程 */
  stopAll(): void;
}
declare const threads: ThreadsSuite;
/** 子线程启动时由 `threads.start(fn, initData)` 传入的结构化初始参数 */
declare var __threadData: any;

/** 毫秒级可中断延迟休眠（等价于 sleep） */
declare function delay(ms: number): void;
/** 按秒延迟休眠，例如 sleepSec(2.5) */
declare function sleepSec(seconds: number): void;
declare function sleepRandom(minMs: number, maxMs?: number): void;
declare function waitRandom(minMs: number, maxMs?: number): void;

interface StopwatchTimer {
  elapsedMs(): number;
  elapsedSec(): number;
  reset(): void;
}
/** 创建运行计时秒表（如控制单号刷满 1200 秒自动停止） */
declare function timer(): StopwatchTimer;
/** 挂机等待直到指定的 24 小时制时间（如 "20:30" 或 "09:00:00"）再继续向下执行 */
declare function waitUntil(timeHHMM: string): boolean;

interface ToastOptions {
  /** 后台跨 App 运行时是否在屏幕顶部弹出原生胶囊通知横幅（默认 true） */
  banner?: boolean;
  /** 显示时长毫秒数（默认 2500，与 durationMs 等价） */
  duration?: number;
  /** 显示时长毫秒数（默认 2500） */
  durationMs?: number;
}
/** 手机悬浮弹窗提示：在 iAutoJS 内显示底部安卓风黑底气泡，跨 App 在 TikTok 内显示顶部原生胶囊横幅（不抢焦点） */
declare function toast(message: string, optionsOrDurationMs?: number | ToastOptions): boolean;
declare function alert(titleOrMessage: string, message?: string): boolean;
declare function confirm(titleOrMessage: string, message?: string): boolean;
declare function prompt(title: string, defaultText?: string, message?: string): string | null;

declare function retry<T>(times: number, intervalMs: number, fn: (attempt: number) => T): T | false;
declare function defineConfig<T extends Record<string, any>>(defaults: T, namespace?: string): T;
declare function saveConfig(values: Record<string, any>, namespace?: string): void;

interface CloudSuite {
  config(): Record<string, any>;
  report(eventName: string, payload?: Record<string, any>): boolean;
  requestHuman(reason?: string | { reason?: string; timeoutMs?: number }, timeoutMs?: number): boolean;
  /** 从 :9100 云控服务器中央共享号池/任务池原子领取 1 条数据（多机并发 100% 零撞号，池空返回 null） */
  popTask<T = any>(poolName?: string, serverUrl?: string): T | null;
  /** 向 :9100 云控服务器中央战果池提交 1 条记录（服务器自动汇总生成 UTF-8 BOM Excel CSV 报表） */
  pushResult(poolName: string, rowData: Record<string, any> | any, serverUrl?: string): boolean;
}
declare const cloud: CloudSuite;
declare function requestHuman(reason?: string | { reason?: string; timeoutMs?: number }, timeoutMs?: number): boolean;
declare function reportCloud(eventName: string, payload?: Record<string, any>): boolean;
declare function popCloudTask<T = any>(poolName?: string, serverUrl?: string): T | null;
declare function pushCloudResult(poolName: string, rowData: Record<string, any> | any, serverUrl?: string): boolean;

interface NotifySuite {
  /** 通用 Webhook JSON 推送 */
  webhook(url: string, payload?: Record<string, any>, headers?: Record<string, string>, timeoutMs?: number): boolean;
  /** iOS Bark 秒级通知推送（支持传纯 DeviceKey 或完整自建 Bark 服务器地址） */
  bark(keyOrUrl: string, titleOrBody: string, maybeBodyOrOptions?: string | Record<string, any>, options?: Record<string, any>): boolean;
  /** 飞书自定义群机器人推送 */
  feishu(webhookUrl: string, titleOrText: string, maybeText?: string): boolean;
  /** 钉钉自定义群机器人推送 */
  dingtalk(webhookUrl: string, text: string): boolean;
  /** 企业微信自定义群机器人推送 */
  wecom(webhookUrl: string, text: string): boolean;
  /** Telegram 机器人消息推送 */
  telegram(botToken: string, chatId: string | number, text: string): boolean;
}
declare const notify: NotifySuite;

interface ConsoleAPI {
  log(...args: any[]): void;
  info(...args: any[]): void;
  debug(...args: any[]): void;
  warn(...args: any[]): void;
  error(...args: any[]): void;
  time(label?: string): void;
  timeEnd(label?: string): void;
}
declare const console: ConsoleAPI;
declare function setTimeout(callback: (...args: any[]) => void, delayMs?: number, ...args: any[]): number;
declare function clearTimeout(timerId: number): void;
declare function setInterval(callback: (...args: any[]) => void, intervalMs?: number, ...args: any[]): number;
declare function clearInterval(timerId: number): void;

interface FlowRule {
  name?: string;
  when: NodeTarget | (() => any);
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
declare function randomChoice<T>(items: T[]): T | undefined;
declare function randomString(length?: number, charset?: string): string;
declare function spintax(template: string): string;
declare function autoDismiss(buttonWords: string | string[]): void;
declare function status(message: string): void;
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
  jumpProfile(usernameOrUid: string): boolean;
  jumpVideo(videoId: string): boolean;
  jumpTag(hashtag: string): boolean;
  comment(spintaxOrText: string, opts?: { usePaste?: boolean }): boolean;
  autoGuard(extraWords?: string[], opts?: { allowSystemAlerts?: boolean }): void;
  solveCaptcha(
    sliderTarget: NodeTarget | [number, number] | { x: number; y: number; width?: number },
    puzzleRegion?: RegionInput | SliderGapOptions | null,
    options?: SolveSliderOptions
  ): SolveSliderResult;
}
declare const tiktok: TikTokSuite;

// ============================================================================
// 8. 底层核心原生引擎接口
// ============================================================================

interface UINodeObject {
  readonly uid: string;
  readonly parentUid: string;
  readonly childUids: string[];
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
  /** 按下标读取子节点（支持负下标，如 child(-1) 取末节点） */
  child(index: number): UINodeObject | null;
  /** 读取除自身外的全部同级兄弟节点 */
  siblings(): UINodeObject[];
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
  label(value: string): NodeSelector;
  labelContains(substring: string): NodeSelector;
  title(value: string): NodeSelector;
  titleContains(substring: string): NodeSelector;
  value(val: string): NodeSelector;
  valueContains(substring: string): NodeSelector;
  id(identifier: string): NodeSelector;
  idContains(substring: string): NodeSelector;
  depth(exactDepth: number): NodeSelector;
  process(processName: string): NodeSelector;
  index(targetIndex: number): NodeSelector;
  visible(isVisible: boolean): NodeSelector;
  includeOffscreen(): NodeSelector;
  enabled(isEnabled: boolean): NodeSelector;
  selected(isSelected: boolean): NodeSelector;
  /** 限定控件所在大致区域（支持 0~1 跨机型屏幕比例或逻辑 pt，自动启用 5pt 智能容差与局部极速探测通道） */
  region(x: number, y: number, width: number, height: number): NodeSelector;
  region(rect: RegionInput): NodeSelector;
  boundsInside(x: number, y: number, width: number, height: number): NodeSelector;
  boundsInside(rect: RegionInput): NodeSelector;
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
  getColorRGB(x: number, y: number): { r: number; g: number; b: number; hex: string } | null;
  matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
  matchColors(points: Array<[number, number, string, number?] | { x: number; y: number; color?: string; hex?: string; sim?: number }>, options?: { sim?: number }): boolean;
  findColor(hexColor: string, options?: ColorSearchOptions): PointPt | null;
  findAllColors(hexColor: string, region?: RegionTuple | null, sim?: number, maxCount?: number, minDistance?: number): PointPt[];
  findMultiColor(firstColor: string, offsets: Array<[number, number, string]>, options?: ColorSearchOptions): PointPt | null;
  findImage(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult | null;
  findAllImages(templatePath: string, options?: ImageMatchOptions | RegionTuple | number): ImageMatchResult[];
  findSliderGap(regionOrOptions?: RegionTuple | SliderGapOptions): SliderGapResult | null;
  compareRegionChange(region?: RegionTuple | null, prevToken?: string | null): { ok: boolean; token: string; changedPercent: number; changedPixels?: number; totalPixels?: number };
  waitScreenChange(region?: RegionTuple | null, timeoutMs?: number, minChangePercent?: number, intervalMs?: number): { ok: boolean; changed: boolean; changedPercent: number; costMs?: number; token?: string };
  getImageSize(path: string): { width: number; height: number } | null;
  resizeImage(srcPath: string, dstPath: string, width: number, height: number, quality?: number): { ok: boolean; path?: string; width?: number; height?: number; bytes?: number; error?: string };
  generateQRCode(text: string, pathOrOptions?: string | QRCodeGenerateOptions, sizePx?: number): QRCodeGenerateResult;
  screenshot(savePath?: string, region?: RegionTuple, quality?: number): ScreenshotSaveResult;
  captureFrame(savePath?: string): { ok: boolean; width?: number; height?: number; scale?: number; pixelWidth?: number; pixelHeight?: number; path?: string; saved?: boolean; error?: string };
  cropImage(srcPath: string | null, x: number, y: number, w: number, h: number, savePath?: string): { ok: boolean; path?: string; width?: number; height?: number; bytes?: number; error?: string };
}

interface DeviceInfo {
  readonly model: string;
  readonly modelName: string;
  readonly name: string;
  readonly machine: string;
  readonly hasHomeButton: boolean;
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
  readonly appBundleId: string;
  readonly appName: string;
  readonly driverActive: boolean;
  readonly orientation: number;

  health(): DeviceHealthInfo;
  freeDiskMB(): number;
  getModel(): string;
  setPowerSave(enabled: boolean): boolean;
  setBrightness(value: number): boolean;
  getBrightness(): number;
  keepScreenOn(enabled?: boolean): boolean;
  mute(): boolean;
  gc(): DeviceHealthInfo;
}

interface GestureAPI {
  tap(x: number, y: number, durationMs?: number): boolean;
  tapNorm(nx: number, ny: number, durationMs?: number): boolean;
  longPress(x: number, y: number, durationMs?: number): boolean;
  swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
  swipeNorm(nx1: number, ny1: number, nx2: number, ny2: number, durationMs?: number): boolean;
  swipePath(points: TrajectoryPoint[], durationMs?: number): boolean;
  multiTouch(paths: Array<Array<[number, number]>>, durationMs?: number): boolean;
  pressKey(key: "home" | "volumeUp" | "volumeDown" | "lock"): boolean;
  inputText(text: string): boolean;
}

interface AppAPI {
  launch(bundleId: string): boolean;
  terminate(bundleId: string): boolean;
  currentBundleId(): string;
  currentInfo(): { bundleId: string; name: string; pid: number };
  openURL(url: string): boolean;
  isInstalled(bundleId: string): boolean;
  info(bundleId: string): { installed: boolean; bundleId: string; version: string; buildVersion: string; name: string; state: "foreground" | "background" | "suspended" | "notRunning" | "unknown" };
}

interface WatcherAPI {
  register(name: string, selector: NodeSelector, handler: (el: UINodeObject) => void): void;
  unregister(name: string): void;
  clear(): void;
  checkNow(): number;
}

/** 多线程安全原子 JSON 键值持久化数据库（落盘于 Documents/data/storage/<namespace>.json，支持对象/数组/数值/布尔/字符串） */
interface StorageAPI {
  /** 打开独立命名空间的持久化存储实例（如 storage.open("tiktok_stats")） */
  open(namespace: string): StorageAPI;
  get<T = any>(key: string, defaultValue?: T): T;
  set(key: string, value: any): boolean;
  /** 原子数值自增/自减计数器，返回更新后的数值 */
  incr(key: string, delta?: number): number;
  has(key: string): boolean;
  keys(): string[];
  all(): Record<string, any>;
  remove(key: string): void;
  clear(): void;
  /** 立即将当前命名空间防抖脏数据强刷落盘 */
  flush(): boolean;
}

interface HttpResponse {
  status: number;
  ok: boolean;
  body: string;
  headers?: Record<string, string>;
  finalUrl?: string;
  error?: string;
}

interface HttpRequestOptions {
  url: string;
  method?: "GET" | "POST" | "PUT" | "DELETE" | "PATCH" | "HEAD" | string;
  headers?: Record<string, string>;
  body?: any;
  json?: any;
  form?: Record<string, any>;
  timeoutMs?: number;
  cookies?: boolean;
  followRedirects?: boolean;
}

interface HttpDownloadResult {
  ok: boolean;
  status: number;
  path?: string;
  bytes?: number;
  error?: string;
}

interface HttpAPI {
  get(url: string, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  postJSON(url: string, payload: any, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  /** 通用全方法 HTTP 请求，支持自定义 Header / Cookie / 重定向开关 / JSON / Form */
  request(options: HttpRequestOptions): HttpResponse;
  put(url: string, payload?: any, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  delete(url: string, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  patch(url: string, payload?: any, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  head(url: string, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  postForm(url: string, fields: Record<string, any>, headers?: Record<string, string>, timeoutMs?: number): HttpResponse;
  /** Multipart 表单上传沙盒文件（如截好的验证码图上传至打码平台） */
  uploadFile(url: string, fieldName: string, filePath: string, options?: { fields?: Record<string, any>; headers?: Record<string, string>; mimeType?: string; fileName?: string; timeoutMs?: number }): HttpResponse;
  /** 并发批量 HTTP 请求（内置并发上限 4，返回与入参同序响应数组） */
  batch(requests: HttpRequestOptions[], options?: { concurrency?: number }): HttpResponse[];
  /** 流式下载远程大文件（如视频/素材）到沙盒 `Documents/data/<saveRelPath>`，零内存膨胀 */
  download(url: string, saveRelPath: string, headersOrTimeout?: Record<string, string> | number, timeoutMs?: number): HttpDownloadResult;
}

interface PiPAPI {
  setStatus(statusText: string): void;
}

interface SystemAPI {
  getClipboard(): string;
  setClipboard(text: string): boolean;
  vibrate(): void;
  saveToAlbum(source: string): boolean;
  saveImageToAlbum(source: string): boolean;
  saveVideoToAlbum(source: string, timeoutSec?: number): boolean;
  downloadAndSaveToAlbum(url: string, options?: { modifyMD5?: boolean; type?: "auto" | "image" | "video"; timeoutSec?: number; headers?: Record<string, string> }): { ok: boolean; type?: string; md5?: string; bytes?: number; error?: string };
  cleanAlbum(keepLastN?: number): number;
  clearAllPhotos(): number;
  modifyFileMD5(dataFilePath: string): string;
  totp(base32Secret: string): string;
  totpRemaining(): number;
  getVolume(): number;
  setVolume(level: number): boolean;
  getNetworkType(): "wifi" | "cellular" | "wired" | "none" | "unknown";
  isLocked(): boolean;
  setOrientation(mode: "portrait" | "portraitUpsideDown" | "landscapeLeft" | "landscapeRight" | "landscape"): boolean;
  isAssistiveTouchEnabled(): boolean;
  setAssistiveTouch(enable: boolean, options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;
  closeAssistiveTouch(options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;
  openAssistiveTouch(options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;
  playSound(path: string): boolean;
  stopSound(): void;
  pinyin(text: string, withTone?: boolean): string;
}

// ============================================================================
// 10. iAutoJS v1.0.1 工作室全套实战实用函数声明（50+ 扩展工具）
// ============================================================================

/** 多坐标节点识别逐点命中明细 */
interface PointNodeHit {
  /** 输入坐标在数组中的序号 (0-based) */
  index: number;
  /** 输入的原始坐标（比例或 pt） */
  inputX: number;
  inputY: number;
  /** 换算到当前设备屏幕后的逻辑 pt 坐标 */
  x: number;
  y: number;
  /** 该坐标是否命中有效原生节点 */
  matched: boolean;
  /** 命中的最佳最小语义节点对象（未命中时为 null） */
  node: UINodeObject | null;
}

interface NodesAtOptions {
  /** 为 true 时返回与输入坐标一一对应的 PointNodeHit[]；默认 false 返回去重后的命中节点数组 UINodeObject[] */
  detailed?: boolean;
  /** 局部微快照展开层数（默认 4，范围 2~5） */
  maxDepth?: number;
  /** 可选附加过滤条件（类型名称、包含文本、NodeCriteria 或自定义过滤回调） */
  filter?: string | NodeCriteria | ((node: UINodeObject) => boolean);
}

/** 将逻辑 pt 区域 [x, y, w, h] 转换为 0~1 跨机型归一化屏幕比例区域 [rx, ry, rw, rh] */
declare function normalizeRegion(rect: RegionInput): RegionTuple;
/** 将 0~1 屏幕比例区域或逻辑 pt 区域统一换算为当前设备的逻辑 pt 矩形 */
declare function resolveRegion(rect: RegionInput): RectPt;

/**
 * 极速抓取指定区域内的原生节点（基于区域自适应网格 Hit-Test + 局部微快照，不遍历全屏大树，彻底避免 TikTok 视频流页卡死）。
 * 原生支持 0~1 跨机型屏幕比例 `[0.78, 0.28, 0.22, 0.56]` 或逻辑 pt `[292, 186, 83, 374]`。
 */
declare function findNodesInRegion(
  region: RegionInput,
  filterOrOptions?: string | NodeCriteria | ((node: UINodeObject) => boolean) | { maxNodes?: number; filter?: string | NodeCriteria | ((node: UINodeObject) => boolean) }
): UINodeObject[];
declare function findNodesInRegion(
  x: number,
  y: number,
  width: number,
  height: number,
  filter?: string | NodeCriteria | ((node: UINodeObject) => boolean)
): UINodeObject[];

/**
 * 多坐标批量极速识别原生节点（支持一次传入多个 `0~1` 跨机型比例坐标 `[[0.912, 0.397], [0.912, 0.502]]` 或逻辑 pt 坐标 `[[342, 265], [342, 335]]`）。
 * 底层自动对命中同一控件的多点做句柄级 O(1) 去重，单次 80~180ms 返回结果。
 */
declare function nodesAt(
  points: Array<[number, number] | PointPt>,
  options: NodesAtOptions & { detailed: true }
): PointNodeHit[];
declare function nodesAt(
  points: Array<[number, number] | PointPt>,
  optionsOrFilter?: (NodesAtOptions & { detailed?: false }) | string | NodeCriteria | ((node: UINodeObject) => boolean)
): UINodeObject[];
declare const recognizeNodesAtPoints: typeof nodesAt;

/** 单坐标极速识别该位置面积最小的最佳语义原生节点（支持 0~1 屏幕比例坐标或逻辑 pt 坐标） */
declare function nodeAt(
  xOrPoint: number | [number, number] | PointPt,
  yOrFilter?: number | string | NodeCriteria | ((node: UINodeObject) => boolean),
  filter?: string | NodeCriteria | ((node: UINodeObject) => boolean)
): UINodeObject | null;

/** XPath 原生节点查询，支持 //Button[@label="Follow"]、//Table/Cell[1]//Button、[contains(@text,"...")]、[last()]、and/or/not、.. */
declare function xpath(expr: string, timeoutMs?: number): UINodeObject[];
/** 返回 XPath 首个匹配节点或 null */
declare function xpathOne(expr: string, timeoutMs?: number): UINodeObject | null;
/** 判断节点/选择器/矩形是否在当前屏幕可视范围内 */
declare function isVisible(target: any): boolean;
declare function findAllById(id: string): UINodeObject[];
declare function findAllExact(text: string): UINodeObject[];
/** 等待单个或多个目标全部消失 */
declare function waitNotExists(target: any | any[], timeoutMs?: number): boolean;
/** 0 等待快捷点字，不存在立即返回 false */
declare function clickTextIf(text: string, opts?: { exact?: boolean; timeoutMs?: number; human?: boolean; jitter?: number; durationMs?: number }): boolean;
declare function clickCenter(nodeOrRect: any, opts?: { timeoutMs?: number; jitter?: number; durationMs?: number }): boolean;
declare function clickOffset(target: any, dx: number, dy: number, opts?: { timeoutMs?: number; jitter?: number }): boolean;
declare function scrollToTop(maxSwipes?: number, opts?: { ratio?: number; durationMs?: number; pauseMs?: number }): number;
declare function scrollToBottom(maxSwipes?: number, opts?: { ratio?: number; durationMs?: number; pauseMs?: number }): number;
declare function swipeUntil<T = any>(targetOrFn: any | (() => T), opts?: { maxSwipes?: number; direction?: "up" | "down" | "left" | "right"; ratio?: number; durationMs?: number; pauseMs?: number; stopAtEnd?: boolean; imageOpts?: ImageMatchOptions }): T | UINodeObject | ImageMatchResult | null;
declare function dumpNodesJSON(opts?: { pretty?: boolean; savePath?: string }): string;

declare function clickImageIf(templatePath: string, opts?: ImageMatchOptions & { random?: boolean; paddingRatio?: number; jitter?: number }): boolean;
declare function waitImageGone(templatePath: string, timeoutMs?: number, opts?: ImageMatchOptions & { intervalMs?: number }): boolean;
declare function matchColors(points: Array<[number, number, string, number?] | { x: number; y: number; color?: string; hex?: string; sim?: number }>, opts?: { sim?: number }): boolean;
declare function findAllColors(hex: string, regionOrOpts?: RegionTuple | { region?: RegionTuple; sim?: number; maxCount?: number; minDistance?: number }, sim?: number): PointPt[];
declare function getColorRGB(x: number, y: number): { r: number; g: number; b: number; hex: string } | null;
declare function hexToRGB(hex: string | { r: number; g: number; b: number }): { r: number; g: number; b: number; hex: string } | null;
declare function colorDiff(c1: string | { r: number; g: number; b: number }, c2: string | { r: number; g: number; b: number }, mode?: "euclidean" | "max" | "manhattan" | "weighted" | "redmean"): number;
declare function compareRegionChange(region?: RegionTuple | null, prevToken?: string | null): { ok: boolean; token: string; changedPercent: number; changedPixels?: number; totalPixels?: number };
declare function waitScreenChange(regionOrOpts?: RegionTuple | { region?: RegionTuple; timeoutMs?: number; minChangePercent?: number; intervalMs?: number }, timeoutMs?: number): { ok: boolean; changed: boolean; changedPercent: number; costMs?: number; token?: string };
declare function ocrRegion(x: number | RegionTuple, y?: number | any, w?: number, h?: number, opts?: any): OCRItem[];
declare function ocrNumbers(regionOrOpts?: RegionTuple | { region?: RegionTuple; parseSocial?: boolean; fast?: boolean }, opts?: { parseSocial?: boolean }): number[];
declare function ocrFindAll(text: string, opts?: { exact?: boolean; ignoreCase?: boolean; region?: RegionTuple; fast?: boolean }): OCRItem[];
declare function ocrClickExact(text: string, timeoutMs?: number, opts?: { ignoreCase?: boolean; region?: RegionTuple; jitter?: number }): boolean;
declare function getImageSize(path: string): { width: number; height: number } | null;
declare function imageToBase64(path: string, opts?: { withDataUri?: boolean }): string | null;
declare function saveBase64Image(b64: string, path: string): boolean;
declare function resizeImage(src: string, dst: string, width: number, height: number, quality?: number): { ok: boolean; path?: string; width?: number; height?: number; bytes?: number; error?: string };
declare function downloadAndSaveToAlbum(url: string, opts?: { modifyMD5?: boolean; type?: "auto" | "image" | "video"; timeoutSec?: number; headers?: Record<string, string> }): { ok: boolean; type?: string; md5?: string; bytes?: number; error?: string };

declare function tapPercent(px: number, py: number, durationMs?: number): boolean;
declare function swipePercent(x1: number, y1: number, x2: number, y2: number, durationOrOpts?: number | any): boolean;
declare function multiTap(x: number, y: number, count?: number, gapMs?: number): number;
declare function rapidTap(target: any, count?: number, opts?: { cps?: number; gapMs?: number; jitter?: number; timeoutMs?: number }): number;
declare function dragNodeTo(src: any, dst: any, durationMs?: number): boolean;
declare function longPressDrag(x1: number, y1: number, x2: number, y2: number, holdMs?: number, moveMs?: number): boolean;
declare function openSettings(section?: "root" | "wifi" | "cellular" | "airplane" | "vpn" | "privacy" | "bluetooth" | "location" | "battery" | "display" | "general" | "about" | "date" | "language" | "notification" | "sound" | "accessibility" | "touch" | "assistivetouch" | "hotspot" | "app" | string, waitMs?: number): boolean;
declare function isAppInstalled(nameOrBundleId: string): boolean;
declare function getAppVersion(nameOrBundleId: string): string;
declare function appState(nameOrBundleId: string): "foreground" | "background" | "suspended" | "notRunning" | "unknown";
declare function getBattery(): number;
declare function isCharging(): boolean;
declare function getVolume(): number;
declare function setVolume(level: number): boolean;
declare function getNetworkType(): "wifi" | "cellular" | "wired" | "none" | "unknown";
declare function isWifiConnected(): boolean;
declare function isLocked(): boolean;
declare function playSound(path: string): boolean;
declare function stopSound(): void;
declare function setOrientation(mode: "portrait" | "portraitUpsideDown" | "landscapeLeft" | "landscapeRight" | "landscape"): boolean;
/** 毫秒级检测当前 iOS 系统小白点 (AssistiveTouch / 辅助触控) 是否处于开启状态（<1ms 底层直读，零界面跳转） */
declare function isAssistiveTouchEnabled(): boolean;
/** 免快捷指令原生开关系统小白点 (AssistiveTouch)：已是目标状态时 <1ms 零跳转秒过；需切换时自动直达系统设置拨动原生开关并自动切回原应用 */
declare function setAssistiveTouch(enable: boolean, options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;
/** 一键关闭系统小白点 (AssistiveTouch)：若原本已关闭则 <1ms 零跳转直接返回 true，彻底替代旧版快捷指令 */
declare function closeAssistiveTouch(options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;
/** 一键开启系统小白点 (AssistiveTouch) */
declare function openAssistiveTouch(options?: { returnApp?: BuiltinAppName | false; returnHome?: boolean }): boolean;

declare function parseCount(str: string | number, defaultVal?: number): number;
declare function extractEmails(text: string): string[];
declare function extractUrls(text: string): string[];
declare function extractPhones(text: string): string[];
declare function extractHashtags(text: string): string[];
declare function extractMentions(text: string): string[];
declare function extractNumbers(text: string): number[];
declare function dateFormat(tsOrDate?: number | string | Date, fmt?: string): string;
declare function timestamp(inSeconds?: boolean): number;
declare function sleepUntil(tsOrISO: number | string | Date): boolean;
declare function uuid(): string;
declare function csvRead<T = Record<string, string>>(path: string, opts?: { asArrays?: boolean }): T[];
declare function csvWrite(path: string, rows: Array<Record<string, any> | any[]>, headers?: string[], opts?: { protectFormula?: boolean }): boolean;
declare function csvAppendRow(path: string, rowOrObj: Record<string, any> | any[], headers?: string[]): boolean;
declare function emojiStrip(text: string): string;
declare function normalizeText(text: string): string;
declare function pinyin(text: string, withTone?: boolean): string;
declare function tryCatch<T, F = undefined>(fn: () => T, fallback?: F | ((err: any) => F)): T | F;
declare function withTimeout<T>(ms: number, fn: (ctx: { deadline: number; isExpired(): boolean; remaining(): number }) => T): T;
declare function debounce<T extends (...args: any[]) => any>(fn: T, waitMs?: number): T & { cancel(): void };
declare function throttle<T extends (...args: any[]) => any>(fn: T, waitMs?: number): T;
declare function rateLimit<T extends (...args: any[]) => any>(maxPerMin: number, fn: T): T & { remaining(): number; reset(): void };

interface CheckpointHandle {
  get<T = any>(key: string, defaultVal?: T): T;
  set(key: string, value: any): boolean;
  merge(obj: Record<string, any>): boolean;
  isDone(stepName: string): boolean;
  done(stepName: string, meta?: any): boolean;
  step<T = any>(stepName: string, fn: () => T): T;
  all(): Record<string, any>;
  flush(): boolean;
  reset(): void;
}
declare function checkpoint(name: string, defaults?: Record<string, any>): CheckpointHandle;

interface LocalPoolHandle<T = any> {
  next(): T | null;
  peek(): T | null;
  add(item: T | T[]): number;
  remove(item: T): number;
  markBad(item: T, reason?: string): number;
  size(): number;
  remaining(): number;
  all(): T[];
  badList(): Array<{ item: T; reason: string; at: number }>;
  reset(newItems?: T[]): void;
}
declare const pool: { create<T = any>(name: string, initialItems?: T[]): LocalPoolHandle<T> };

interface LocalQueueTask<T = any> {
  id: string;
  payload: T;
  status: "pending" | "leased" | "done" | "failed";
  attempts: number;
  maxRetries: number;
  createdAt: number;
  leaseUntil: number;
  lastError: string;
}
interface LocalQueueHandle<T = any> {
  push(payload: T, opts?: { id?: string; maxRetries?: number }): string;
  reclaimExpired(): number;
  pop(leaseMs?: number): LocalQueueTask<T> | null;
  ack(id: string): boolean;
  fail(id: string, reason?: string): boolean;
  requeue(id: string): boolean;
  stats(): { total: number; pending: number; leased: number; done: number; failed: number };
  clear(): void;
}
declare const queue: { open<T = any>(name: string): LocalQueueHandle<T> };

declare const sms: {
  waitCode(cfg: { url?: string; method?: string; headers?: Record<string, string>; body?: any; fetch?: () => any; extract?: (resp: any) => string | null; pattern?: RegExp | string; timeoutMs?: number; intervalMs?: number }): string | null;
};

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
declare const sys: SystemAPI;
