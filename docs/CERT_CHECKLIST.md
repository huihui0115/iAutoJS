# P12 个人证书购买 / 核验避坑清单（买前必看）

> **核心忠告**：拿到证书前先别急着下单普通“万能签”，先问清楚下面 3 句话；拿到文件后立刻用本项目的 `tools/check_cert.ps1` 一键验真伪和权限。

---

## 一、下单前必问的 3 句话

直接复制发给提供方确认：

1. **“这个 P12 是 `Apple Development`（开发/调试证书，支持 `get-task-allow` / WDA / JIT）吗？还是只有 `Apple Distribution`（Ad-Hoc 分发证书）？”**
   - **强烈推荐**：优先选 **开发版 (`Apple Development`)**，或者 **“开发 + 分发双证”**。
   - **原因**：`Self-Runner` / `XCTest` / `testmanagerd` 在所有 iOS 15–27 上对 **Development 证书**兼容性最好，不会卡在 `get-task-allow = false`；即使你同时拿到分发证，我们也可以在 Stage 1 一并对比实测。
2. **“描述文件（`.mobileprovision`）里带 `Network Extensions`（VPN 扩展）权限吗？是不是通配符 `*` 描述文件？”**
   - **通配符 `*`**：推荐，后续改 Bundle ID 方便。
   - **`Network Extensions`**：**加分项，不是硬门槛**。有它，后期可以把“重启后手机免电脑自激活”的本地回环 VPN 直接打进同 1 个 IPA；没有它，也可以先用电脑一键激活器拔线脱机，或配合开源 `LocalDevVPN`。
3. **“需要提供手机 UDID，是否会给独立的 `.p12` + 密码 + `.mobileprovision` 三个信息？”**
   - 必须能拿到原始文件（`.p12` 和 `.mobileprovision`），不要买那种只能在网页点一下装死包、拿不到证书文件的“共享企业签”。

---

## 二、三种证书方案对比

| 方案 | 证书类型 | `get-task-allow` | 有效期 | 适合阶段 | 风险/备注 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **免费 Apple ID（推荐先备一个）** | `Apple Development` | ✅ `true` | 7 天一签 | **Stage 1 开发测试零成本** | 无需花钱，随时可做对照测试 |
| **第三方 UDID 个人开发证** | `Apple Development` | ✅ `true` | 通常 1 年 | 个人尝鲜 | 拼车账号存在被苹果吊销（掉签）及条款风险，**务必要确认是开发版而非纯分发版** |
| **第三方 UDID 普通分发证** | `Apple Distribution` | ❌ `false` | 通常 1 年 | 仅普通 App | **可能无法拉起传统 XCTest**；若已买，Stage 1 会实测 `PureProto` 路径 |
| **苹果官方 \$99 个人开发者账号** | 开发 + 分发全套权限 | ✅ `true`（开发证） | 1 年（官方续费） | **长期稳定自用最稳** | 自己掌控后台，可自由开 `Network Extensions` / `App Groups`、可绑 100 台设备、几乎不掉签 |

---

## 三、拿到证书后 5 秒一键核验

把你的 `.p12` 和 `.mobileprovision` 放到 `f:\ios自动化\certs\` 目录（**已被 `.gitignore` 屏蔽，不会上传 GitHub**），然后在 PowerShell 运行：

```powershell
cd f:\ios自动化
.\tools\check_cert.ps1 -P12Path ".\certs\你的证书.p12" -Password "你的密码" -ProvisionPath ".\certs\你的描述文件.mobileprovision"
```

如果已经知道手机 UDID，加上 `-DeviceUdid "你的UDID"` 会顺便核对你的手机是否真的写进了描述文件：

```powershell
.\tools\check_cert.ps1 -P12Path ".\certs\你的证书.p12" -Password "你的密码" -ProvisionPath ".\certs\你的描述文件.mobileprovision" -DeviceUdid "00008140-XXXXXXXX"
```

### 如何看懂验签结果
- **证书类型显示 `Apple Development` + `get-task-allow: true`**：✅ **完美，方案一全版本通吃！**
- **证书类型显示 `Apple Distribution` + `get-task-allow: false`**：⚠️ **属于分发证**，传统 XCTest 调试通道会被拒；明天先用 Stage 1 POC 实测 `Self-Runner` 与纯协议通道，同时建议备一个免费 Apple ID 做对照。
- **`Network Extensions` 为 `true`**：✅ 后期支持把本地回环 VPN 塞进同 1 个 IPA 实现纯机内自激活。

---

## 四、获取 iPhone 16 Pro Max 的 UDID

买个人证书通常需要先提交 UDID。明天手机插上电脑并点击「信任此电脑」后，直接跑一行命令即可拿到（无需装第三方助手）：

```powershell
f:\ios自动化\.venv\Scripts\python.exe -m pymobiledevice3 usbmux list
```

输出里的 `UniqueDeviceID`（或 `Identifier`）就是你的 **UDID**。
