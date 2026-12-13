/**
 * iAutoJS v0.2.0 自动化脚本完整 TypeScript 类型声明文件
 * 作用：在 VS Code 或内置 Web IDE 中编写 .js 脚本时提供完整的中文代码补全与参数提示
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

/** 原生无障碍节点对象 */
interface UINodeObject {
  readonly uid: string;
  /** 节点类型，如 "Button"、"StaticText"、"TextField"、"Cell"、"Switch"、"Other" */
  readonly type: string;
  /** 无障碍标识符 (accessibilityIdentifier) */
  readonly id: string;
  /** 标签文案 (label) */
  readonly label: string;
  /** 标题文案 (title) */
  readonly title: string;
  /** 合并文本（优先 label，其次 title / value） */
  readonly text: string;
  /** 当前值 (value) */
  readonly value: string;
  /** 逻辑坐标矩形 (pt) */
  readonly bounds: RectPt;
  /** 所在树深度 */
  readonly depth: number;
  /** 是否可见 */
  readonly visible: boolean;
  /** 是否启用可交互 */
  readonly enabled: boolean;
  /** 是否选中 */
  readonly selected: boolean;
  /** 所属进程或来源标识 */
  readonly process: string;

  /** 获取父节点，根节点返回 null */
  parent(): UINodeObject | null;
  /** 获取直接子节点数组 */
  children(): UINodeObject[];

  /** 物理坐标点击（取节点中心 + 随机抖动 pt，最通用稳定） */
  click(jitterPt?: number): boolean;
  /** 长按节点中心 */
  longClick(durationMs?: number): boolean;
  /** 无障碍语义触发点击（AXPress，无需坐标不被遮挡） */
  performClick(): boolean;
  /** 点击该节点并向其中输入文本 */
  setText(text: string): boolean;
  /** 对该节点的矩形区域执行局部 Apple Vision OCR 文字识别 */
  ocr(): OCRItem[];
}

/** 链式原生节点选择器（在原生 Swift/ObjC 层过滤） */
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

/** OCR 识别结果项（坐标已自动换算为屏幕左上角原点逻辑点 pt） */
interface OCRItem {
  text: string;
  confidence: number;
  bounds: RectPt;
}

/** Apple Vision 硬件加速 OCR 接口 */
interface OCRAPI {
  /** 识别全屏或指定逻辑矩形区域 [x, y, width, height] 的全部文字 */
  recognize(region?: [number, number, number, number]): OCRItem[];
  /** 查找包含指定子串的第一个 OCR 结果（支持超时轮询） */
  findText(substring: string, timeoutMs?: number, region?: [number, number, number, number]): OCRItem | null;
  /** 查找包含指定文字的条目并点击其中心，成功返回 true */
  clickText(substring: string, timeoutMs?: number, region?: [number, number, number, number]): boolean;
}

/** 找色与多点找色选项 */
interface ColorSearchOptions {
  /** 搜索逻辑矩形区域 [x, y, width, height]，默认全屏 */
  region?: [number, number, number, number];
  /** 颜色相似度 (0.5 ~ 1.0)，默认 0.92 */
  similarity?: number;
  /** 扫描步长（逻辑点 pt，默认 2） */
  step?: number;
}

/** 内存级高速取色与多点找色接口 */
interface ImagesAPI {
  /** 获取屏幕逻辑坐标 (x, y) 处的颜色字符串 "#RRGGBB" */
  getColor(x: number, y: number): string;
  /** 比对逻辑坐标 (x, y) 处颜色是否与目标 "#RRGGBB" 匹配 */
  matchColor(x: number, y: number, hexColor: string, similarity?: number): boolean;
  /** 单点找色，命中返回 {x, y}，未命中返回 null */
  findColor(hexColor: string, options?: ColorSearchOptions): PointPt | null;
  /**
   * 多点找色（Auto.js / 按键精灵 / 快点JS 兼容格式）
   * @param firstColor 基准点颜色 "#RRGGBB"
   * @param offsets 相对基准点的逻辑偏移数组：[[dxPt, dyPt, "#RRGGBB"], ...]
   * @param options 搜索区域与相似度
   */
  findMultiColor(
    firstColor: string,
    offsets: Array<[number, number, string]>,
    options?: ColorSearchOptions
  ): PointPt | null;
}

/** 当前设备只读信息 */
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

/** 触控手势与键盘按键接口（坐标默认逻辑点 pt；带 Norm 后缀为 0~1 归一化坐标） */
interface GestureAPI {
  tap(x: number, y: number, durationMs?: number): boolean;
  tapNorm(nx: number, ny: number, durationMs?: number): boolean;
  longPress(x: number, y: number, durationMs?: number): boolean;
  swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
  swipeNorm(nx1: number, ny1: number, nx2: number, ny2: number, durationMs?: number): boolean;
  pressKey(key: "home" | "volumeUp" | "volumeDown" | "lock"): boolean;
  inputText(text: string): boolean;
}

/** 跨 App 应用生命周期控制 */
interface AppAPI {
  launch(bundleId: string): boolean;
  terminate(bundleId: string): boolean;
  currentBundleId(): string;
  openURL(url: string): boolean;
}

/** 全局弹窗守护器（在 sleep / findOne 等待期间自动触发） */
interface WatcherAPI {
  register(name: string, selector: NodeSelector, handler: (el: UINodeObject) => void): void;
  unregister(name: string): void;
  clear(): void;
  /** 立即手动执行一轮弹窗巡检，返回触发的规则数 */
  checkNow(): number;
}

/** 本地键值持久化存储（跨脚本重启保留配置与进度） */
interface StorageAPI {
  get(key: string, defaultValue?: string): string | null;
  set(key: string, value: string): void;
  remove(key: string): void;
  clear(): void;
}

/** 同步 HTTP 网络请求接口（用于拉取任务配置或上报执行结果） */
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

/** 画中画 PiP 悬浮窗状态更新接口 */
interface PiPAPI {
  /** 更新画中画悬浮窗顶部标题/步骤提示 */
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
