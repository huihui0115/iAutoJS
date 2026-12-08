# 明日插线实测 5 分钟操作手册

明天拿到证书、把 **iPhone 16 Pro Max (`iOS 27.0`)** 用数据线连上电脑后，按顺序跑下面 4 步（也可以直接告诉我“连好了”，我来替你执行）：

---

## 第 1 步：手机解锁 & 信任此电脑

1. 用原装/支持数据传输的 Type-C 线连到 Windows 电脑。
2. 手机解锁，弹出 **“要信任此电脑吗？”** 点 **信任** 并输入锁屏密码。
3. *(如需开启开发者模式)* 进入 `设置 → 隐私与安全性 → 开发者模式` 打开并按提示重启一次。如果看不到入口，第 2 步脚本会提示如何一键显示。

---

## 第 2 步：运行 Stage 0 真机协议探路（约 1 分钟）

```powershell
cd f:\ios自动化

# 基础只读探测（查设备信息、开发者模式、DDI、RSD 服务列表、DVT 截屏、axAuditDaemon 节点服务）
.\.venv\Scripts\python.exe .\tools\stage0_probe\probe.py

# 如果提示 DDI 未挂载，加 --mount 自动下载并挂载开发者镜像
.\.venv\Scripts\python.exe .\tools\stage0_probe\probe.py --mount

# （可选）同时通过 axAuditDaemon 导出前台节点样本到 output/ax_nodes_sample.txt
.\.venv\Scripts\python.exe .\tools\stage0_probe\probe.py --dump-nodes

# （可选）顺便实测一次免 WDA 点击屏幕中心（会真实触发一次点击！）
.\.venv\Scripts\python.exe .\tools\stage0_probe\probe.py --test-tap
```

运行完会在 `tools/stage0_probe/output/` 下生成：
- `probe_report.md`（完整中文诊断报告）
- `probe_report.json`（原始服务列表与耗时数据）
- `test_screenshot.png`（若 DVT 截屏成功）

---

## 第 3 步：核验 P12 个人证书（约 10 秒）

把 `.p12` 和 `.mobileprovision` 放进 `f:\ios自动化\certs\`（切勿放到别的目录误上传 Git），运行：

```powershell
.\tools\check_cert.ps1 `
  -P12Path ".\certs\你的证书.p12" `
  -Password "你的密码" `
  -ProvisionPath ".\certs\你的描述文件.mobileprovision"
```

---

## 第 4 步：触发 GitHub Actions 云端编译 Stage 1 单包 IPA

> **提示**：你本机的 `gh` CLI 令牌已过期，先重新登录一次：

```powershell
gh auth login -h github.com
```

然后告诉我你的 GitHub 仓库地址（例如 `https://github.com/huihui0115/你的仓库.git`），我会帮你：
1. 关联远程仓库并推送代码（确认不包含任何 `certs/` 证书文件）。
2. 手动触发 `.github/workflows/build-ios-ipa.yml`（在 GitHub `macos-26` 上用 `XcodeGen` + `xcodebuild` 编译，耗时约 3–5 分钟）。
3. 把产出的未签名 `iAutoJS-unsigned.ipa` 下载回本地。
4. 用你的 P12 签名装进 iPhone 16 Pro Max，打开 App 点击 **「1. 扫描 DDI」「2. 测试 dlopen XCTest」「3. 运行 JS 自检」**，同时在电脑浏览器打开 `http://<手机IP>:8900` 远程联调！

---

## 明天给我发的一句话

直接把 **Stage 0 跑完的 `probe_report.md` 结论 + 证书验签结果 + 你的 GitHub 仓库名** 丢给我（或者直接说“手机插好了，证书放在 certs 里了，密码是 xxx，你来跑”——注意如果不想把密码发聊天里，你自己跑 `check_cert.ps1` 把结果贴出来就行），我们立刻进入 Stage 1 实机测试！
