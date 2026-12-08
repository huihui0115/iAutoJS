# iAutoJS 技术架构详细设计

## 1. 核心设计原则

1. **严格单 IPA**：不拆成 `WDA + 宿主 App` 两个包；脚本引擎、节点引擎、视觉兜底、本地调试服务、悬浮窗全部打包进唯一主程序 `iAutoJS.app`。
2. **驱动层与业务层彻底解耦**：脚本只面对统一的 `node()` / `gesture` / `app` / `ocr` / `images` API；底层可按 iOS 版本与证书权限自动切换驱动。
3. **跨版本动态分发**：所有 iOS 私有类与私有方法全部通过 Objective-C runtime (`NSClassFromString` / `NSSelectorFromString` / `respondsToSelector:`) 调用，不静态链接私有头文件，避免云端 Xcode SDK 版本升级或老系统运行时直接崩溃。
4. **热更新优先**：iOS 原生壳只在改底层能力时走 GitHub Actions 云编译；业务 JS 脚本与 Web 调试台全部支持局域网热推送，1 秒生效。

---

## 2. iOS 15 – 27 协议分层适配

| 版本段 | 开发者模式 | DDI 镜像格式 | DDI 挂载路径特征 | 主机通信通道 | 关键服务 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **15.0 – 15.x** | 无 | 传统 DMG + `.signature` | `/Developer/Library/...` | `usbmuxd` / Wi-Fi `lockdownd` (62078) | `com.apple.testmanagerd.lockdown.secure`<br>`com.apple.instruments.remoteserver.DVTSecureSocketProxy`<br>`com.apple.accessibility.axAuditDaemon.remoteserver` |
| **16.0 – 16.x** | 必需 | 传统 DMG + `.signature` | `/Developer/Library/...` | 同上 | 同上 |
| **17.0 – 17.3** | 必需 | Personalized DDI (Cryptex) | `/System/Developer/Library/...` | RSD + QUIC `RemoteXPC` | `com.apple.dt.testmanagerd.remote`<br>`com.apple.instruments.dtservicehub`<br>`com.apple.accessibility.axAuditDaemon.remoteserver.shim.remote` |
| **17.4 – 18 / 26** | 必需 | Personalized DDI (Cryptex) | `/System/Developer/Library/...` | `CoreDeviceProxy` (`CDTunnel` TCP) | 同上 + (iOS 18+) `com.apple.coredevice.hid.*` / `displayservice` |
| **27.0+** | 必需 | Personalized DDI (Cryptex) | `/System/Developer/Library/...` | 同上 + 6 位码 `RemotePairing` 自配对 | 同上 |

---

## 3. 双驱动抽象 (`AutomationDriver`)

```swift
// 统一驱动接口契约（Stage 2 完整实现）
protocol AutomationDriver: AnyObject {
    var name: String { get }
    var isActive: Bool { get }
    var supportsNodeTree: Bool { get }
    var supportsRawGestures: Bool { get }

    func snapshotTree(maxDepth: Int, includeSpringBoard: Bool, visibleOnly: Bool) throws -> [UINode]
    func tap(point: CGPoint, durationMs: Int) throws
    func swipe(points: [CGPoint], durationMs: Int) throws
    func performSemanticAction(nodeId: String, action: String) throws -> Bool
    func inputText(_ text: String) throws
    func pressButton(_ button: String) throws
    func screenshotJPEG(quality: Float) throws -> Data
    func launchApp(bundleId: String) throws
}
```

### 3.1 `SelfRunnerDriver`（主驱动，iOS 15 – 27）
- 激活时（PC 激活器 / 本机回环自激活）挂载 DDI 并通过 `testmanagerd` DTX 协议授权主 App 的 `pid`。
- 进程内调用 `setenv("XCTestSessionIdentifier", uuid, 1)`，避免外部进程注入环境变量被 AMFI 剥离。
- 依次动态加载 `XCTAutomationSupport.framework` / `XCTestCore.framework` / `XCTest.framework`（按系统版本扫描候选路径）。
- 握手 `XCTRunnerDaemonSession`，关闭/跳过 `waitForQuiescence` 空闲等待。
- 直调 `XCAXClient_iOS` 获取 `XCUIElementSnapshot`，直调 `XCSynthesizedEventRecord` + `XCPointerEventPath` 合成触摸，直调 `_XCT_requestScreenshot` 取帧。

### 3.2 `PureProtoDriver`（备选/无水印驱动，iOS 18 – 27）
- 复用 Rust `jkcoxson/idevice`，以配对文件连接本机 `axAuditDaemon`（节点树）+ `CoreDevice HID`（无 `Automation Running` 水印点击/滑动）+ `DVT screenshot`（截屏）。
- 适用于 **iOS 18+** 且追求无水印或无 `XCTest` 权限的场景。

---

## 4. 原生节点树性能优化规范

1. **属性投影**：默认仅请求以下 9 个核心字段，避免拉取巨型自定义无障碍字典：
   `elementType`, `identifier`, `label`, `title`, `value`, `frame`, `enabled`, `selected`, `visible`（可选 `hittable`）。
2. **深度与视口裁剪**：默认 `maxDepth = 32`、`visibleOnly = true`；若容器 `frame` 宽高为 0 或完全在屏幕外（除非显式 `.includeOffscreen()`），直接剪枝。
3. **原生过滤**：`NodeQuery` 在 Swift 层过滤完再转成轻量的 `JSNodeProxy` 对象暴露给 JS，单次 `findOne()` 目标耗时 **30–150 ms**。
4. **双点击策略**：
   - `el.click()`：取 `frame` 中心点 + 可配置随机抖动（如 ±3pt），走物理触控合成（最稳、兼容自定义 View）。
   - `el.performClick()`：走无障碍语义 `AXPress`（无需坐标可见，防轻微遮挡）。
5. **多进程合并**：每次查询先查前台活跃应用，若开启 `includeSystemAlerts`（默认开启）则同步检查 `SpringBoard` 顶层弹窗。
6. **去空闲卡死**：禁止自动等待界面动画静止；改用脚本层显式等待 `findOne(timeoutMs)`。

---

## 5. 坐标系统一 (`CoordinateMapper`)

- **节点 `frame` 单位**：逻辑点（`pt`，例如 iPhone 16 Pro Max 竖屏 `440 x 956 pt`）。
- **截屏图像单位**：物理像素（`px`，`@3x` 下为 `1320 x 2868 px`）。
- **归一化坐标**：`(0.0 ~ 1.0, 0.0 ~ 1.0)`，跨机型脚本推荐使用。
- `CoordinateMapper` 统一记录 `(screenPtWidth, screenPtHeight, scale, orientation)`，保证节点坐标、OCR 识别框、找图坐标、触控输入永远在同一逻辑坐标系下无缝互转。

---

## 6. JS 脚本引擎与安全中断

- **Stage 1–2**：基于系统自带 `JavaScriptCore.framework`（0 额外体积），在独立串行 `DispatchQueue` 中运行脚本，所有阻塞操作（`sleep` / `findOne` / `waitFor`）每 50ms 轮询一次 `isCancelled` 原子标记，点击“停止”后立即抛出内部 `ScriptCancelledException` 退出。
- **Stage 2 后期可选**：实现同一 `ScriptEngine` 协议的 `QuickJSRuntime`，利用 QuickJS 的 `JS_SetInterruptHandler` 做到即使遇到 `while (true) {}` 无 `sleep` 死循环也能 10ms 内强杀。

---

## 7. 本地 HTTP / WebSocket 调试协议（端口 `8900`）

Stage 1 已内置零依赖 `NWListener` HTTP 服务，接口约定如下：

| 方法与路径 | 用途 |
| :--- | :--- |
| `GET /` | 返回内置轻量 Web 控制台 HTML |
| `GET /api/status` | 返回设备信息、PID、iOS 版本、分辨率、驱动状态、签名自检结果 |
| `GET /api/logs` | 返回最近 200 条结构化运行日志 (JSON) |
| `POST /api/probe/ddi` | 扫描设备上已挂载的开发者镜像与 `XCTest` 框架路径 |
| `POST /api/probe/xctest` | 尝试 `dlopen` `XCTest` 并反射探测关键私有类/方法 |
| `POST /api/js/run` | 接收 JSON `{"code": "..."}` 热执行一段 JS 脚本 |
| `POST /api/js/stop` | 立即请求中断当前运行中的 JS 脚本 |
| `GET /api/nodes` | *[Stage 1 激活后 / Stage 2]* 导出当前前台原生节点树 JSON |
| `WS /ws/stream` | *[Stage 3]* 推送实时画面帧与日志流 |
