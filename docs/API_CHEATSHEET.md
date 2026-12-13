# iAutoJS v0.4.0 全量极简英文 API、高速找图与苹果 7 防杀后台手册

> **核心特性**：**免越狱、免巨魔、单 IPA 约 3.2MB 极致小巧**、**0 内存手动释放**（内置 `MemoryAndDeviceMonitor` 死守苹果 7 `<75MB` 安全红线）、**纯 `Accelerate` 硬件 2~7ms 跨分辨率找图**、**`withSnapshot` 锁帧查节点**、**内置自建云控服务器 WebSocket Agent**。

---

## 一、 VS Code + AI（Codex / DeepSeek / Claude）自动写代码指南

1. **在 VS Code 中打开 `f:\ios自动化` 文件夹**：
   - **iAutoJS Studio v0.4.0** 插件在右上角与底部状态栏提供 **`▶ Run iPhone` (`Alt+R`)**、**`■ Stop` (`Alt+S`)**、**`📸 Snap UI` (`Alt+I`)** 和 **`📲 Deploy`**。
   - 运行或部署脚本时，CLI 会**自动扫描并同步本地 `require("./...")` 模块以及 `clickImage("xxx.png")` 引用的本地 PNG 小图模板**到手机！
2. **命令行与 MCP 工具速查**：
   - `.\iauto.cmd inspect --ocr`：抓取当前真机截图与高密度原生节点列表
   - `.\iauto.cmd eval "click('Profile')"`：在隔离会话中单步执行极简 JS 表达式
   - `.\iauto.cmd template crop like_btn.png 330 420 42 42`：直接从真机屏幕截取制作找图模板
   - `.\iauto.cmd template test like_btn.png`：实测真机 `Accelerate` 找图坐标与毫秒耗时
   - `.\iauto.cmd run scripts\my_task.js --clear-logs --wait 15`：推送试跑并流式收集日志
   - `.\iauto.cmd deploy scripts\my_task.js`：保存到手机脱机脚本库

---

## 二、 iPhone 7 / 6s Plus (`2GB RAM`, `iOS 15.x`) 防杀后台与极限性能专享套件

```javascript
// 1. 开启四重防杀后台双保险（微幅无声混音 2.5s 自动断流复活 + 零耗电 3km 基站保活防 TikTok 直播抢麦挂起）
keepAlive({ audio: true, location: true });

// 2. 开启挂机降亮度 (2%) 省电防发热降频模式
setPowerSave(true);

// 3. A9/A10 芯片极速英文 OCR（fast 模式提速 3~4 倍，耗时仅 ~90ms）
setOcrLang(["en-US"]);
setOcrMode("fast");

// 4. 实时查看物理内存 (phys_footprint)、Jetsam 余量、电量与发热状态，必要时主动泄压 GC
log("Health:", device.health());

// 5. 16GB/32GB 老机型长期发视频必加：精准删除脚本导入的历史相册视频（保留最近 2 个，绝不误删个人照片）
cleanAlbum(2);
```

---

## 三、 Accelerate 毫秒级跨分辨率找图、锁帧查节点与增强 OCR

### 1. 零体积 `Accelerate` (`vDSP`) 跨 `@2x/@3x` + Alpha 遮罩找图（2~7ms）
```javascript
// 支持 Web Studio『✂️ 截小图』框选保存、本地 templates/ 自动同步，自动兼容 @2x 苹果7 与 @3x 6sP/16PM
clickImage("like_icon.png");                             // 等待最多 3s 并拟人随机偏移点击小图
clickImage("close_ad.png", 1500, { region: [260, 0, 150, 180], threshold: 0.85 });

const hit = findImage("coin_badge.png", { threshold: 0.82 });
if (hit) log(`Found at (${hit.centerX}, ${hit.centerY}) score=${hit.score}`);

// 截取全屏或局部区域落盘到沙盒 Documents/data/
screenshot("templates/custom_btn.png", [300, 500, 60, 60]);
```

### 2. `withSnapshot` 锁帧极速批处理（0 重复跨进程 IPC）
```javascript
// 闭包内所有 exists / findOne / findImage / matchColor 共享同 1 次节点树与同 1 张截屏！
withSnapshot(() => {
  if (exists("Live") || exists("Sponsored")) {
    tiktok.next();
  } else if (existsImage("follow_plus.png") && chance(0.2)) {
    clickImage("follow_plus.png", 0);
  }
});
```

### 3. 彩色字体提取二值化 OCR（专治花哨 TikTok 视频背景字幕）
```javascript
// 先提取纯白 (#FFFFFF) 字幕并二值化剔除动态背景，再送入 Vision 识别
const items = ocrAll({ region: [20, 420, 330, 160], color: "#FFFFFF", tolerance: 40, mode: "fast" });
```

---

## 四、 TikTok 高阶防风控、DeepLink 秒跳与云控人工接管

```javascript
ensureCountry("US");                                     // 断言代理出口国家，不符立即震动熔断保号
tiktok.autoGuard();                                      // 自动消除系统与 App 弹窗

tiktok.jumpProfile("khaby.lame");                        // 秒跳指定主页（支持数字 UID 原生 Scheme 直跳）
tiktok.jumpVideo("7350000000000000000");                 // 原生 Scheme 秒跳指定视频
tiktok.jumpTag("fitness");                               // 秒跳指定话题页

// 读取配置：本地单机用默认值，上云控服务器后自动无缝接收中控下发的参数覆盖！
const cfg = defineConfig({ maxVideos: 30, likeRate: 0.14 });

// 遇到滑块验证码时原地挂起脚本并推送截图到中控台，人工点过验证码后无缝继续运行！
if (exists("Verify to continue")) {
  if (!requestHuman("TikTok slider captcha")) abort("Human verification timed out");
}

// 向自建云控服务器实时上报业务战报
reportCloud("video_engaged", { liked: true, fansCount: readBelow("Followers") });
```
