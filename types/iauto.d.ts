/**
 * iAutoJS 自动化脚本 TypeScript 类型声明文件
 * 作用：在 VS Code 中编写 .js 脚本时提供完整的中文代码补全与参数提示
 * 提示：在脚本顶部添加 `/// <reference path="../types/iauto.d.ts" />` 即可启用
 */

/** 屏幕逻辑点矩形（单位：pt） */
interface RectPt {
  x: number;
  y: number;
  width: number;
  height: number;
  /** 中心点 X */
  centerX: number;
  /** 中心点 Y */
  centerY: number;
}

/** 原生无障碍节点对象 */
interface UINodeObject {
  /** 节点类型，如 "Button"、"StaticText"、"TextField"、"Cell"、"Other" */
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
  /** 是否可交互启用 */
  readonly enabled: boolean;
  /** 是否处于选中状态 */
  readonly selected: boolean;
  /** 所属进程名（如目标 App 或 "SpringBoard"） */
  readonly process: string;

  /** 获取父节点（Stage 2） */
  parent(): UINodeObject | null;
  /** 获取子节点列表（Stage 2） */
  children(): UINodeObject[];

  /** 物理坐标点击（取节点中心 + 微小随机偏移，最通用） */
  click(jitterPt?: number): boolean;
  /** 长按节点中心 */
  longClick(durationMs?: number): boolean;
  /** 无障碍语义触发点击（AXPress，不依赖物理坐标可见） */
  performClick(): boolean;
  /** 在输入框节点内输入文本 */
  setText(text: string, clearFirst?: boolean): boolean;
  /** 对该节点区域进行局部 Vision OCR 识别（用于 WebView/Canvas 混合兜底） */
  ocr(): OCRItem[];
}

/** 链式原生节点选择器（在原生 Swift/ObjC 层过滤，零全量 XML 开销） */
interface NodeSelector {
  /** 精确匹配节点类型（如 "Button"、"StaticText"） */
  type(elementType: string): NodeSelector;
  /** 精确匹配文本（label / title / value） */
  text(value: string): NodeSelector;
  /** 包含文本 */
  textContains(substring: string): NodeSelector;
  /** 正则匹配文本 */
  textMatches(regexPattern: string): NodeSelector;
  /** 精确匹配 accessibilityIdentifier */
  id(identifier: string): NodeSelector;
  /** 包含 accessibilityIdentifier */
  idContains(substring: string): NodeSelector;
  /** 过滤是否可见（默认 true） */
  visible(isVisible: boolean): NodeSelector;
  /** 包含屏幕外不可见节点 */
  includeOffscreen(): NodeSelector;
  /** 过滤是否启用 */
  enabled(isEnabled: boolean): NodeSelector;
  /** 过滤是否选中 */
  selected(isSelected: boolean): NodeSelector;
  /** 限制节点必须位于指定逻辑矩形区域内 */
  boundsInside(x: number, y: number, width: number, height: number): NodeSelector;
  /** 限制最大扫描深度（默认 32） */
  maxDepth(depth: number): NodeSelector;
  /** 是否合并 SpringBoard 系统弹窗节点（默认 true） */
  includeSystemAlerts(include: boolean): NodeSelector;

  /** 立即查找所有匹配节点 */
  findAll(): UINodeObject[];
  /** 在超时时间内轮询查找第一个匹配节点（默认 0ms 不等待） */
  findOne(timeoutMs?: number, intervalMs?: number): UINodeObject | null;
  /** 立即判断是否存在匹配节点 */
  exists(): boolean;
  /** 阻塞等待直到节点消失，超时返回 false */
  waitGone(timeoutMs: number, intervalMs?: number): boolean;
}

/** OCR 识别单项 */
interface OCRItem {
  text: string;
  confidence: number;
  bounds: RectPt;
}

/** 当前设备只读信息 */
interface DeviceInfo {
  readonly model: string;
  readonly systemVersion: string;
  /** 逻辑屏宽 (pt) */
  readonly width: number;
  /** 逻辑屏高 (pt) */
  readonly height: number;
  /** 缩放倍率（如 3.0 表示 @3x） */
  readonly scale: number;
  /** 物理屏宽 (px) */
  readonly pixelWidth: number;
  /** 物理屏高 (px) */
  readonly pixelHeight: number;
  /** 当前 iAutoJS 进程 PID */
  readonly pid: number;
  /** 驱动是否已激活 */
  readonly driverActive: boolean;
}

/** 触控手势接口（坐标默认逻辑点 pt；带 Norm 后缀为 0~1 归一化坐标） */
interface GestureAPI {
  tap(x: number, y: number, durationMs?: number): boolean;
  tapNorm(nx: number, ny: number, durationMs?: number): boolean;
  longPress(x: number, y: number, durationMs?: number): boolean;
  /** 贝塞尔缓动滑动 */
  swipe(x1: number, y1: number, x2: number, y2: number, durationMs?: number): boolean;
  swipeNorm(nx1: number, ny1: number, nx2: number, ny2: number, durationMs?: number): boolean;
  /** 物理按键："home" | "volumeUp" | "volumeDown" | "lock" */
  pressKey(key: "home" | "volumeUp" | "volumeDown" | "lock"): boolean;
  inputText(text: string): boolean;
}

/** 应用生命周期控制 */
interface AppAPI {
  launch(bundleId: string): boolean;
  terminate(bundleId: string): boolean;
  currentBundleId(): string;
}

/** 全局弹窗守护器（Stage 2） */
interface WatcherAPI {
  /** 注册后台规则：一旦选择器命中则自动执行回调 */
  register(name: string, selector: NodeSelector, handler: (el: UINodeObject) => void): void;
  unregister(name: string): void;
  clear(): void;
}

/** 创建原生节点选择器 */
declare function node(): NodeSelector;
/** 打印运行日志（同步推送到 App 界面与 Web 调试台） */
declare function log(...args: any[]): void;
/** 可安全中断的休眠（毫秒） */
declare function sleep(ms: number): void;
/** 检查当前脚本是否已被用户请求停止 */
declare function isStopped(): boolean;

declare const device: DeviceInfo;
declare const gesture: GestureAPI;
declare const app: AppAPI;
declare const watcher: WatcherAPI;
