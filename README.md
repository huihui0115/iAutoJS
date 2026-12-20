# iAutoJS v0.9.0 — 工作室专属免越狱单包 iOS 自动化框架

> **定位**：自有定制、内部工作室多机矩阵专用——**免越狱、免巨魔、无 WDA、严格 1 个单包 IPA（~3.66 MB）**。  
> **覆盖版本**：**iOS 15.0 – iOS 27.0+**（主力适配 **iPhone 6s Plus / iPhone 7 `2GB RAM`** 及 **iPhone 12 / iPhone 16 Pro Max**）。  
> **核心特征**：进程内原生无障碍节点树 + Apple Vision OCR & Accelerate 多尺度找图 + 单包内置 `10.7.0.2/24` 瞬时自回环（零第三方软件）+ 无声混音/基站双保活与画中画日志窗 + `:8900` 免口令 Web Studio + `:9100/admin` 工作室云控群控与中央号池 + 全仓 `sync_version.py` 单一真相源。

---

## 核心特性（v0.9.0）

1. **极轻单包 & 2GB RAM 稳跑**：单包未签名 IPA 仅 `~3.66 MB`，`iPhone 12` 运行稳态内存仅 `~41–48 MB`；内置 `withSnapshot` 锁帧、`keepAlive` 双保活、音量急停（`muteDevice()` 自动静默防误停）与 `Not authorized` 自动降级续期自愈。
2. **完整混合感知 & 竞品精华零膨胀吸收**：
   - 原生节点树（`node()` / `clickRightOf` / `readBelow` / `setDriverSettings()` 跳过动画等待）；
   - 高速图色与 OCR（`Accelerate vDSP` 粗精两级找图、`images.captureFrame()`、`cropImage()`、滑块缺口定位、二维码生成与扫描）；
   - 拟人手势与免 Root 多指（`humanTap` / `humanSwipe` / `swipePath` / `pinchIn` / `pinchOut` / `multiTouch`）；
   - 云控与工具套件（`cloud.popTask` / `cloud.pushResult` 自动透传 `sourcePool` 防撞号、`notify.*` 业务码校验、`fs.appendCSV` BOM 防公式注入、`threads.start(fn, initData)`、`require('.json')`）。
3. **免口令 Web Studio & 工作室云控群控台**：
   - 手机内网 `http://<手机IP>:8900` 免口令直开（支持实时画面、节点拾取、框选切模板、一键复制 HTTP 回退）；
   - 电脑端 `tools/cloud_server_demo.py`（`:9100/admin`）：多机投屏墙、远程控屏（自动续期租约 + 扣除黑边坐标换算）、中央号池原子抢单与 CSV 汇总。
4. **一键自动化签名、加机与开发工具链**：
   - `tools/iauto_signer.py` 集成 App Store Connect API 免网页自动注册新手机 UDID（`3/100`）、双层权限重签与 2–3 秒批量装机；
   - `tools/oneclick_activator.py` 激活完毕后强制执行「原生节点树 + 真机截屏 JPEG」双项脱机验收；
   - `tools/vscode-iautojs/` 工作室 IDE 插件（搜局域网/USB 手机、静态体检波浪线、右键 Eval 选中代码、20+ 高频代码片段）；
   - `tools/iauto_mcp_server.py` 接入 Codex / Claude Code / DeepSeek 等 MCP AI 客户端。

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
