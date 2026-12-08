# iAutoJS — 自研 iOS 免越狱单包自动化脚本框架

> **目标**：免越狱、免巨魔、纯软 **1 个 IPA**、兼容 **iOS 15 – 27**、以**原生节点树**为核心、支持 **JavaScript** 热更新脚本，全程 **Windows + GitHub Actions** 无 Mac 开发。

## 目录结构

```text
f:\ios自动化\
├── .github/workflows/
│   └── build-ios-ipa.yml       # GitHub Actions macOS 云端构建未签名 IPA（手动触发省额度）
├── core-rust/                  # [Stage 2] Rust 协议层骨架 (jkcoxson/idevice → .xcframework)
├── docs/
│   ├── ARCHITECTURE.md         # 详细技术架构、iOS 15-27 协议适配与节点引擎设计
│   ├── CERT_CHECKLIST.md       # 购买/核验 P12 个人证书避坑清单（买证前必看！）
│   └── TOMORROW_QUICKSTART.md  # 明日插线实测 5 分钟操作手册
├── examples/
│   └── demo.js                 # 示例 JS 自动化脚本（链式节点 + 状态机 + 弹窗 Watcher）
├── ios/
│   ├── project.yml             # XcodeGen 工程配置（无需手写 .pbxproj）
│   └── iAutoJS/                # Stage 1 单包 iOS POC (Swift + Objective-C, iOS 15.0+)
│       ├── App/                # SwiftUI 极简诊断与控制界面
│       ├── Engine/             # SelfRunnerBridge(ObjC) / NodeSelector / JSRuntime / LocalServer
│       └── Resources/          # Info.plist (含本地网络权限声明)
├── tools/
│   ├── check_cert.ps1          # 一键核验 .p12 + .mobileprovision 证书类型与权限
│   └── stage0_probe/           # Stage 0 真机协议探路工具 (基于 pymobiledevice3)
└── types/
    └── iauto.d.ts              # VS Code JS 脚本智能提示类型定义
```

## 快速入口

1. **准备证书前先看**：[docs/CERT_CHECKLIST.md](docs/CERT_CHECKLIST.md)
2. **明天插线直接开测**：[docs/TOMORROW_QUICKSTART.md](docs/TOMORROW_QUICKSTART.md)
3. **查看完整架构设计**：[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)

## 安全提醒

`.gitignore` 已屏蔽 `*.p12`、`*.mobileprovision`、`*.mobiledevicepairing`、`*.ipa`、`certs/` 等敏感文件。请将证书统一放进本地 `certs/` 目录，**切勿提交到任何远程 Git 仓库**。
