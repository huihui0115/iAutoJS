# iAutoJS v1.0.0 — 工作室专属免越狱单包 iOS 自动化框架

> **定位**：自有定制、内部工作室多机矩阵专用——**免越狱、免巨魔、无 WDA、严格 1 个单包 IPA（~3.77 MB）**。  
> **覆盖版本**：**iOS 15.0 – iOS 27.0+**（主力适配 **iPhone 6s Plus / iPhone 7 `2GB RAM`** 及 **iPhone 12 / iPhone 16 Pro Max**）。  
> **核心特征**：进程内原生无障碍节点树（`DaemonSessionXPC` 闪电直出 `80~150ms`）+ 硬件直出 JPEG 截屏（`~130ms`）+ `GET /api/stream/mjpeg` 共享帧扇出低延迟投屏 + Rust 并发 TCP/SOCKS5 竞速自激活（`<1.5s`）+ 画中画实时日志浮窗 + 250+ 工作室实战标准库函数 + `:8900` 免口令 Web Studio + `:9100/admin` 工作室云控群控大屏。

---

## 核心特性（v1.0.0 正式版）

1. **极轻单包 & 2GB RAM 硬核稳跑**：
   - 未签名 IPA 仅 `~3.77 MB`，`iPhone 12` 稳态内存 `~43–46 MB`；
   - `DispatchSemaphore` 毫秒级急停（`<1ms` 唤醒）、`storage` 紧凑 JSON 200ms 后台防抖刷盘（200 次 `incr` 仅 `1ms`，提速 `~1000×`）、根治 `JSArgs.rawValue` 三处 `null` 桥接边界 Bug；
   - 根治画中画 `AVKitErrorDomain:-1001`（`.moviePlayback` 无 `.mixWithOthers` + 可见顶层宿主 + KVO 就绪稳启 + 默认右中贴边自动缩小）。
2. **原生底层引擎全面跃迁**：
   - **节点与触控**：预缓存 10 个核心 `SEL` + 细粒度拆锁 + 自动识别并缓存 iOS 26 `DaemonSessionXPC` 高速全树通道（`80~150ms` 稳定输出 `80~160+` 节点，零 `XCUIApplication` XPC 异常）；
   - **硬件直出截屏 & 实时流**：`XCUIScreen.screenshotWithPreferredEncoding:rect:error:` 硬件直出 JPEG（`282ms → ~130ms`），新增 `GET /api/stream/mjpeg` 单例共享帧扇出（`6+ FPS`，多观众不重复截屏，无人观看 0% CPU）与 `O(N)` 增量 Chunked 解码；
   - **图色与视觉**：单帧像素指针复用（同帧微秒级比色）、Base64 `SHA256` 防串图、2D 积分图滑块缺口检测（提速 10–25×）、支持 `|` 多色联合与 `-DRDGDB` 偏色；
   - **并发竞速自激活**：Rust 单 Tokio Runtime `JoinSet` 并发探活全部路由通道，首命中即复用 TCP 流进入 CDTunnel 授权并立即取消其余候选，双端防撞车零覆写。
3. **250+ 工作室实战函数全家桶（v1.0.0 新增 50+ 高频套件）**：
   - **XPath 与节点**：`xpath` / `xpathOne` / `node.child(i)` / `node.siblings()` / `isVisible` / `findAllById` / `findAllExact` / `waitNotExists` / `clickTextIf` / `clickCenter` / `clickOffset` / `scrollToTop` / `scrollToBottom` / `swipeUntil` / `dumpNodesJSON`；
   - **图色 / OCR / 媒体**：`clickImageIf` / `waitImageGone` / `matchColors` / `findAllColors` / `getColorRGB` / `hexToRGB` / `colorDiff` / `compareRegionChange` / `waitScreenChange` / `ocrRegion` / `ocrNumbers` / `ocrFindAll` / `ocrClickExact` / `getImageSize` / `imageToBase64` / `saveBase64Image` / `resizeImage` / `downloadAndSaveToAlbum`（下载→改MD5→存相册→清缓存一条龙）；
   - **拟人触控 / 系统与应用**：`tapPercent` / `swipePercent` / `multiTap` / `rapidTap` / `dragNodeTo` / `longPressDrag` / `openSettings` / `isAppInstalled` / `getAppVersion` / `appState` / `getBattery` / `isCharging` / `getVolume` / `setVolume` / `getNetworkType` / `isWifiConnected` / `isLocked` / `playSound` / `stopSound` / `setOrientation`；
   - **全功能 HTTP / 数据解析 / 持久化**：`http.request` / `put` / `delete` / `patch` / `head` / `postForm` / `uploadFile` / `batch`、`parseCount`、正则抽取六件套（`extractEmails/Urls/Phones/Hashtags/Mentions/Numbers`）、`dateFormat` / `timestamp` / `sleepUntil` / `uuid` / `crypto.sha1/sha512/hash`、`csvRead/Write/AppendRow`、`emojiStrip` / `normalizeText` / `pinyin`、`tryCatch` / `withTimeout` / `debounce` / `throttle` / `rateLimit`、`checkpoint`、`pool.create`、`queue.open`、`sms.waitCode`。
4. **一键签名装机、Web 工作台与开发生态**：
   - `tools/iauto_signer.py` 集成 App Store Connect API 免网页自动注册新机 UDID + 双层全权限重签 + 2 秒批量装机；
   - `tools/vscode-iautojs/` 工作室 IDE 插件 `v1.0.0`（局域网/USB 多机发现、静态体检波浪线、右键 Eval、30+ 高频代码片段）；
   - `tools/iauto_mcp_server.py` 接入 Codex / Claude Code / DeepSeek 等 MCP AI 编码助手。

---

## 目录结构

```text
f:\ios自动化\
├── .github/workflows/build-ios-ipa.yml  # GitHub Actions (macos-15-intel) 编译 Rust + Swift/ObjC IPA
├── core-rust/                           # Rust idevice C-FFI (配对/自激活 + catch_unwind 防护)
├── dist/                                # 本地构建产物 (IPA / Activator.exe / .vsix)
├── docs/                                # API_MANUAL.html / DEVELOPER_GUIDE.md / 架构与证书文档
├── ios/                                 # XcodeGen 工程 (iAutoJS 主程序 + TunnelProv 扩展)
├── projects/tiktok_demo_1001/           # 多文件模块化脚本示例工程
├── tools/
│   ├── sync_version.py                  # 单一真相源全仓版本号一键同步
│   ├── iauto_signer.py                  # 苹果 API 自动加机 + 双层全权限重签装机
│   ├── oneclick_activator.py            # 一键激活 + 节点/截屏双项脱机验收
│   ├── cloud_server_demo.py             # :9100/admin 工作室云控大屏与中央号池
│   ├── iauto_cli.py / iauto_client.py   # 多机发现、调试、增量热推 CLI 与客户端
│   ├── iauto_project.py                 # 工程初始化、静态体检与 IAPKG2 打包
│   ├── iauto_mcp_server.py              # 标准 MCP Server
│   ├── win_activator/                   # Windows 原生启动器源码
│   └── vscode-iautojs/                  # VS Code 工作室插件
└── types/iauto.d.ts                     # 完整 TypeScript / VS Code 中文补全声明
```

## 常用命令

```powershell
# 一键从 ios/project.yml 同步全仓版本号
.\.venv\Scripts\python.exe tools\sync_version.py

# 重签安装并执行双项脱机验收
.\.venv\Scripts\python.exe tools\iauto_signer.py --udid <手机UDID>

# 工程静态体检与打包
.\iauto.cmd project check projects\tiktok_demo_1001
.\iauto.cmd project pack projects\tiktok_demo_1001
```

## 安全提醒

`.gitignore` 已严格隔离 `certs/`、`*.p12`、`*.p8`、`*.mobileprovision`、`*pairing*.plist`、`*.ipa`、`dist/`、`server_data/`，严禁提交到远程仓库。
