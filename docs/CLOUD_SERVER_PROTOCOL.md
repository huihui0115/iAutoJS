# iAutoJS v0.4.0 自建云控 / 群控中控服务器标准协议规范 (WebSocket v1)

> **适用场景**：当你后期在云服务器或本地机房搭建一台集中控制服务器，批量管理几十到上百台 **iPhone 7 / 6s Plus / 16 Pro Max** 时，手机端单包 `iAutoJS v0.4.0` 已内置零依赖原生云控引擎 **`CloudAgent`**（无需重改 IPA，直接在手机端『云控与日志』页或通过 `/api/cloud/config` 填入你的 `ws://` 或 `wss://` 地址即可自动接入！）。

---

## 一、 连接握手与鉴权

- **连接方向**：手机端主动向服务器发起出站 WebSocket 长连接（天然穿透手机 NAT / 4G / 不同路由网段，无需给手机配公网 IP 或端口映射）。
- **推荐 Endpoint**：`ws://<你的服务器IP>:9100/ws/v1/agent`（公网部署推荐 Nginx 反代 `wss://` TLS）。
- **HTTP 握手请求头**：
  - `X-Device-Id`: `dev_xxxxxxxxxxxxxxxx`（由手机端写入 iOS `Security` Keychain 硬件钥匙串，卸载或重签覆盖安装 IPA 永不改变！）
  - `Authorization`: `Bearer <token>`（若配置了鉴权 Token）
- **自动重连**：断网或服务器重启时，手机端按 `2s -> 4s -> 8s -> 16s -> 30s`（加随机抖动）指数退避自动重连。

---

## 二、 统一 JSON 信封格式 (Text Frame)

除高速实时投屏帧采用紧凑二进制帧外，所有控制指令与上报事件均采用 UTF-8 JSON 信封：

```json
{
  "v": 1,
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "type": "agent.register",
  "ts": 1765600000123,
  "deviceId": "dev_8a91c02f1b3e4d70",
  "payload": {}
}
```

---

## 三、 手机端上报消息 (`Phone -> Server`)

### 1. 上线注册 `agent.register`（建连后立即发送 1 次）
```json
{
  "deviceId": "dev_8a91c02f1b3e4d70",
  "alias": "A01",
  "tags": ["US", "TikTok", "iPhone7"],
  "appVersion": "0.4.0",
  "model": "iPhone",
  "machine": "iPhone9,1",
  "systemVersion": "15.8.3",
  "widthPt": 375,
  "heightPt": 667,
  "scale": 2,
  "wifiIP": "192.168.1.108",
  "driverActive": true,
  "jsRunning": false,
  "health": {
    "footprintMB": 38.4,
    "availableMB": 612.0,
    "totalRAMMB": 1998.0,
    "isLowMemoryDevice": true,
    "battery": 96,
    "charging": true,
    "thermalState": "nominal",
    "powerSave": false
  }
}
```

### 2. 15 秒周期心跳 `agent.heartbeat`
携带当前 `jsRunning`、`activeScript`、`taskId`、`waitingHuman`、`statusBanner`、`foregroundApp` 及最新 `health`（内存、电量、发热状态）。服务器若超过 45 秒未收到某台手机心跳即可标记为离线告警。

### 3. 2.5 秒增量批量日志 `log.batch`（无新日志时不发送，极省带宽）
```json
{
  "taskId": "task_10086",
  "items": [
    { "seq": 41, "ts": "15:30:01.120", "level": "JS", "msg": "[IP Guard] OK -> 38.x.x.x (US / Los Angeles)" },
    { "seq": 42, "ts": "15:30:08.450", "level": "JS", "msg": "[Video 1] Double-tap liked ❤️" }
  ]
}
```

### 4. 任务执行完毕 `task.finished`
```json
{
  "taskId": "task_10086",
  "name": "tiktok_warmup.js",
  "ok": true,
  "error": "",
  "durationMs": 284510
}
```

### 5. 请求人工打码/接管 `human.required` & 自定义业务上报 `agent.event`
- 当脚本调用 `requestHuman("遇到滑块验证码")` 时，手机自动挂起当前线程并上报 `human.required`（内含 `reason` 与当前屏幕 `screenshotBase64`），中控网页弹窗提醒操作员远程点过滑块后发送 `human.resume` 即可让脚本无缝继续！
- 当脚本调用 `reportCloud("lead_found", { user: "@abc", fans: "120K" })` 时，手机上报 `agent.event`，服务器可直接入库 PostgreSQL/MySQL。

---

## 四、 服务器下发指令 (`Server -> Phone`)

### 1. 下发自动化任务 `task.start`（支持随包下发小图模板与参数覆盖！）
```json
{
  "v": 1,
  "id": "req_01",
  "type": "task.start",
  "payload": {
    "taskId": "task_10086",
    "name": "tiktok_warmup.js",
    "saveToLibrary": false,
    "config": {
      "maxVideos": 40,
      "likeRate": 0.18,
      "targetCountry": "US"
    },
    "files": [
      { "path": "templates/like_icon.png", "base64": "iVBORw0KGgoAAA..." },
      { "path": "modules/common.js", "content": "exports.hello = () => log('hi');" }
    ],
    "code": "const cfg = defineConfig({ maxVideos: 20, likeRate: 0.1 }); log('Cloud cfg:', cfg);"
  }
}
```
> **亮点**：脚本里只需写 `const cfg = defineConfig({ maxVideos: 20 })`，本地单机调试用默认值 `20`，云控下发 `config: { maxVideos: 40 }` 时自动覆盖为 `40`，**一套代码单机与云控零修改通用**！

### 2. 紧急停止任务 `task.stop`
`{ "v": 1, "id": "req_02", "type": "task.stop", "payload": {} }`

### 3. 单步远程执行表达式 `cmd.eval`
`{ "v": 1, "id": "req_03", "type": "cmd.eval", "payload": { "code": "device.health()" } }` -> 手机返回 `cmd.result`。

### 4. 跨机型归一化远程控屏 `cmd.touch`（群控同屏同步操作利器）
使用 `0.0 ~ 1.0` 归一化坐标 `rx, ry`，在 `@2x` 苹果 7 与 `@3x` 16 Pro Max 上可精准点击同一相对位置：
- 点击：`{ "action": "tap", "rx": 0.5, "ry": 0.82, "durationMs": 45 }`
- 滑动：`{ "action": "swipe", "rx": 0.5, "ry": 0.78, "rx2": 0.5, "ry2": 0.22, "durationMs": 280 }`
- 输入：`{ "action": "text", "text": "hello tiktok" }`
- 物理键：`{ "action": "key", "key": "home" }`

### 5. 按需分级屏幕流 `screen.start` / `screen.stop`（带 60s 自动租约保护）
- 开启投屏：`{ "type": "screen.start", "payload": { "mode": "wall", "format": "binary", "leaseSeconds": 60 } }`
  - `"wall"`（百机群控墙省流档）：约 `1.3 fps`，低码率 JPEG，百台同屏带宽极低；
  - `"control"`（单机放大精控档）：约 `4.5 fps`，高清晰度 JPEG。
  - 前端每 30 秒续发一次 `screen.start` 即可续期；若操作员直接关掉网页，60 秒租约到期后手机**自动停止截屏推流（平时 0% CPU 截屏损耗）**！
- **二进制帧格式 (`Binary Frame`, 16 字节固定头 + JPEG 数据)**：
  - `Bytes 0..3`: ASCII `"IAJS"` (`0x49 0x41 0x4A 0x53`)
  - `Byte 4`: `frameType = 1`
  - `Byte 5`: `mode` (`1 = wall`, `2 = control`)
  - `Bytes 6..7`: `widthPt` (`UInt16` Big-Endian 逻辑点宽度)
  - `Bytes 8..9`: `heightPt` (`UInt16` Big-Endian 逻辑点高度)
  - `Bytes 10..15`: 保留字节 `0`
  - `Bytes 16..end`: 原始 JPEG 图像字节流（前端可直接 `new Blob([data.slice(16)], { type: "image/jpeg" })` 零解码渲染！）
  - *注：若后端不想解析二进制帧，可在 `screen.start` 传 `"format": "json"`，手机会以 `screen.frame` JSON Base64 发送。*

### 6. 人工验证完成放行 `human.resume`
`{ "v": 1, "id": "req_06", "type": "human.resume", "payload": { "approved": true } }`

---

## 五、 附：立即可跑的轻量云控服务端 Demo

仓库已附带零额外配置参考服务端 [`tools/cloud_server_demo.py`](../tools/cloud_server_demo.py)，后期搭建服务器时可直接参考或基于 FastAPI / Go / Node.js 扩展。
