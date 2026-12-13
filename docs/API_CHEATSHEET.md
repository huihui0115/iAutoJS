# iAutoJS v0.2.1 极简英文 API 速查表（TikTok 自动化专版）

> **设计原则**：**0 内存手动释放**（无需任何 `release()`）、**全机型自适应坐标**（iPhone 6s Plus `414x736` / iPhone 7 `375x667` / 16 Pro Max `440x956` 一套脚本通用）、**默认自带拟人随机抖动与按压时长**（抵抗 TikTok 行为风控）。

---

## 1. TikTok 专属高阶套件 (`tiktok.*`)

```javascript
setOcrLang(["en-US"]);       // 英文区必加：在 6sP / 7 老芯片上 OCR 速度翻倍、更省内存
tiktok.autoGuard();          // 一行开启全局弹窗后台守护 (自动点掉 Allow / Not Now / Skip / Got it)

tiktok.open();               // 启动 TikTok (自动识别国际版 musically 与亚太版 Trill)
tiktok.restart();            // 强退并重启 TikTok (切小火箭节点或白屏卡死后常用)
tiktok.kill();               // 强退 TikTok

tiktok.watch(6, 15);         // 拟人随机观看 6 ~ 15 秒
tiktok.like();               // 在视频安全区随机位置拟人双击点赞
tiktok.next();               // 拟人右手拇指微弧度上拨刷下一条视频
tiktok.prev();               // 拟人下滑回看上一条视频
tiktok.openProfile("khaby.lame"); // 直达指定博主主页
```

---

## 2. 一行点击与查找（多态 `click`）

| 极简写法 | 作用说明 |
| :--- | :--- |
| `click("Follow")` | 等待包含 `"Follow"` 的原生节点（默认等 3 秒）并在安全区内随机偏移点击 |
| `click("Follow", 6000)` | 自定义最长等待 6 秒 |
| `clickExact("Log in")` | 精确文本匹配并点击（防止误点包含该词的长句） |
| `clickId("like_btn")` | 按控件无障碍 `id` 点击（跨多国语言最稳定！） |
| `click(200, 450)` | 坐标点击（自动附加 `±2.5pt` 随机偏移与 `36~76ms` 随机按压时长） |
| `clickIf("Not now")` | **0 等待瞬时点击**：当前屏幕有就点并返回 `true`，没有立刻返回 `false` |
| `clickAny(["Skip", "Later"])` | 扫一遍当前屏幕，命中列表里任意一个词立刻点掉 |
| **`smartClick("Claim")`** | **双擎万能点**：先用 `80ms` 原生节点找，没节点自动无缝降级用 **Vision OCR** 识字点击！ |
| `longClick("text", 800)` | 长按节点或坐标 `longClick(200, 400, 800)`（如长按视频点 `Not interested`） |
| `doubleTap()` | 双击点赞（也可传 `doubleTap(x, y)`） |

---

## 3. 等待、判断与读取

| 极简写法 | 作用说明 |
| :--- | :--- |
| `wait("For You", 8000)` | 等待出现并返回节点对象（超时返回 `null`） |
| `waitAny(["For You", "Log in"], 10000)` | 等待多个特征词任意一个出现，返回命中的词（秒判账号登录状态） |
| `waitGone("Loading...", 8000)` | 等待加载框消失 |
| `exists("Following")` | 当前屏幕是否存在该节点（返回 `true / false`） |
| `readText(node().id("followers"))` | 一行读取目标节点的文字内容 |

---

## 4. 全机型自适应滑动 & 输入框打字

| 极简写法 | 作用说明 |
| :--- | :--- |
| `nextVideo()` / `prevVideo()` | TikTok 信息流拟人上下刷视频 |
| `swipeUp()` / `swipeDown()` | 通用拟人上下翻页（可传比例 `swipeUp(0.6)`） |
| `swipeLeft()` / `swipeRight()` | 通用拟人左右滑动（如在视频页左滑进博主主页） |
| `back()` | iOS 屏幕左边缘向右滑返回上一页 |
| `scrollClick("Log out", 6)` | 当前屏没看到就自动上滑翻页，最多翻 6 屏，找到立刻点 |
| `input("Nice video! 🔥")` | 直接向当前已弹起键盘的焦点框输入文字（支持英文/中文/Emoji） |
| `input("Add comment...", "Nice!")` | 先自动点开 `"Add comment..."` 输入框，拟人停顿后再输入文字 |

---

## 5. 应用控制（内置海外常用 App 简称）

```javascript
openApp("tiktok");        // TikTok (国际版/亚太版自适应)
openApp("shadowrocket");  // 小火箭 Shadowrocket
openApp("capcut");        // CapCut 剪映海外版
openApp("instagram");     // Instagram / youtube / telegram / whatsapp / gmail / x / safari / settings
restartApp("tiktok");     // 强退并重开
killApp("tiktok");        // 强退
home();                   // 回桌面
```

---

## 6. 免释放 OCR 与找色

```javascript
const items = ocrAll();                        // 全屏 Vision OCR，返回 [{text, confidence, bounds}]
ocrClick("Sign up", 3000);                     // 纯视觉找字点击

const hex = getColor(200, 400);                // 取坐标颜色 "#RRGGBB"
clickColor("#FE2C55", [300, 300, 114, 350]);   // 在右侧区域找红心颜色并点击
const pt = findColors("#FE2C55", "5|0|#FFFFFF,0|5|#FE2C55", [0, 0, 414, 736], 0.92);
```

---

## 7. 拟人防风控与状态悬浮窗

```javascript
sleepRandom(4000, 9500);   // 随机停留 4 ~ 9.5 秒
if (chance(0.15)) { ... }  // 15% 随机概率触发动作
status("Warmup 8/30");     // 同时输出日志 + 刷新画中画悬浮窗顶部状态文字
```

---

## 8. iPhone 6s Plus / iPhone 7 (`iOS 15.8.x`) 挂机贴士

1. **无需开启开发者模式**：iOS 15 系统没有开发者模式开关限制，签名装好 App 后，插电脑双击 `dist\iAutoJS-Activator.exe` 按回车自动挂载 iOS 15 DDI 并激活，拔线即可脱机运行。
2. **2GB 内存长时间稳定挂机**：`v0.2.1` 已在底层所有抓树、截屏、OCR 与找色路径包裹 `@autoreleasepool` 毫秒级即时回收图像内存；建议在跑英文区 TikTok 时在脚本首行加上 `setOcrLang(["en-US"])`。
