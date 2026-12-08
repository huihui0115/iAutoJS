# core-rust（Stage 2 预留目录）

本目录用于封装基于 Rust **`jkcoxson/idevice`** 的跨版本（iOS 15 – 27）协议静态库，最终在 GitHub Actions 上交叉编译为 `LibIAutoProto.xcframework`（`aarch64-apple-ios`），同时也可编译为 Windows 单文件一键激活器 `iauto-activator.exe`。

## 为什么 Stage 1 暂不编译本目录？

1. **先用 `tools/stage0_probe/probe.py` 实测 iOS 27.0 暴露的真实服务名与隧道行为**，避免盲写协议代码。
2. 保持 Stage 1 云端编译在 **1–2 分钟内完成**，快速验证 P12 证书权限与 `Self-Runner` `dlopen(XCTest)` 结果。

## Stage 2 计划模块

- `pairing`：`.mobiledevicepairing` / `RPPairing` 导入 + iOS 27 6 位 PIN 码 `RemotePairing` 自配对（参考 `StikDebug/StikPair`）
- `mounter`：iOS 15–16 传统 DMG & iOS 17–27 Personalized DDI 自动挂载
- `tunnel`：`lockdownd` / QUIC RSD / `CoreDeviceProxy` (`CDTunnel`) 四代通道统一封装
- `testmanagerd`：DTX 控制会话与 PID 授权握手
- `ax_hid`：（iOS 18+ 无水印备选）`axAuditDaemon` 节点读取 + `CoreDevice HID` 触控
- `ffi`：C ABI 头文件导出供 `ios/iAutoJS` Swift/ObjC 直接调用
