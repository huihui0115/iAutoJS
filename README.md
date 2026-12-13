# iAutoJS v0.2.0 — 自研 iOS 免越狱单包自动化脚本框架

> **定位**：独属于自己的 **免越狱、免巨魔、无 WDA、纯软严格 1 个单 App** iOS 自动化脚本框架。  
> **覆盖版本**：**iOS 15.0 – iOS 27.0+**（已在 iPhone 16 Pro Max `iOS 27.0` 真机闭环验证）  
> **核心引擎**：**进程内原生无障碍节点树**（80–110 ms 级快照）+ **Apple Vision 硬件加速 OCR & 内存级多点找色** + **JavaScript 热更新脚本** + **无声混音后台保活 & 画中画实时日志悬浮窗** + **电脑三栏可视化 Web Studio** + **iOS 27 免电脑 6 位码自激活**。

---

## 核心特性

1. **严格单包脱机架构**：无需额外安装 WDA Runner / `.xctest` 插件，单 App 进程内直调 `XCAXClient_iOS` 与 `XCPointerEventPath`，激活后拔掉数据线即可 100% 脱机跨 App 运行。
2. **后台保活 + 画中画悬浮窗**：内置无声混音后台保活（不打断抖音/音乐），支持 `AVPictureInPictureController` 悬浮窗实时滚动显示运行日志，点击悬浮窗暂停按钮即可紧急停止脚本。
3. **混合感知与全套 JS API**：完整提供 `node()` 链式节点选择器（含 `parent()` / `children()` / `performClick()` / `setText()` / `SpringBoard` 弹窗自动合并）、`gesture`、`app`（`launch` / `terminate` / `openURL`）、`ocr`（`Vision.framework` 神经网络加速）、`images`（高速取色与多点找色）、`watcher`（全局弹窗自动守护）、`storage`、`http`、`pip`，配套 [types/iauto.d.ts](types/iauto.d.ts) VS Code 智能补全。
4. **电脑端可视化 Web Studio**：浏览器访问 `http://<手机IP>:8900`（或 USB 零延迟 `http://127.0.0.1:18900`），实时投屏 + 鼠标点选高亮原生节点 + 一键生成选择器代码 + 反向控屏 + 吸管取色。
5. **双模式激活**：
   - **Windows 一键激活器**：双击 `dist/iAutoJS-Activator.exe`，自动挂载 DDI + 授权 PID + 脱机验收，拔线即用。
   - **iOS 27 免电脑无线自激活**：集成 Rust `jkcoxson/idevice` 纯软件用户态 `CDTunnel`（无需 VPN 扩展权限，免费个人 Apple ID 签名同样可用），完成一次 6 位码本机配对后即可在手机端一键免电脑自激活。

---

## 目录结构

```text
f:\ios自动化\
├── .github/workflows/
│   └── build-ios-ipa.yml       # GitHub Actions (macos-26) 编译 Rust xcframework + 未签名 IPA
├── core-rust/                  # Rust jkcoxson/idevice C-FFI 静态库 (6位码自配对 + 纯软件CDTunnel自激活)
├── dist/                       # 本地构建产物 (iAutoJS-unsigned.ipa / iAutoJS-Activator.exe)
├── docs/                       # 架构文档、P12 证书避坑清单与快速上手指南
├── examples/
│   └── demo.js                 # 跨 App 原生节点 + Watcher + Vision OCR 混合示例脚本
├── ios/
│   ├── project.yml             # XcodeGen 工程声明文件
│   └── iAutoJS/                # 单包 iOS 主程序 (Swift + Objective-C, iOS 15.0+)
│       ├── App/                # 四标签工作台 UI 与核心协调器 AppController
│       ├── Engine/             # SelfRunnerBridge / NodeSelector / VisionEngine / KeepAlivePiP / SelfPairing / JSRuntime / LocalServer
│       └── Resources/          # Info.plist
├── tools/
│   ├── oneclick_activator.py   # 全自动 DDI 挂载 + PID 授权 + Web Studio 转发核心引擎
│   └── win_activator/          # Go 原生 Windows 一键激活器源码 (编译为 dist/iAutoJS-Activator.exe)
└── types/
    └── iauto.d.ts              # 完整 TypeScript / VS Code 中文代码补全声明文件
```

## 安全提醒

`.gitignore` 已严格拦截 `*.p12`、`*.mobileprovision`、`*pairing*.plist`、`*.ipa`、`certs/`、`dist/` 等敏感文件，**切勿将个人证书提交到远程 Git 仓库**。
