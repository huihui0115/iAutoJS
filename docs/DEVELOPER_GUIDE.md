# iAutoJS 开发文档大全（函数速查 + 实战实例手册）

> **阅读说明**：
> - 本手册收录了 `iAutoJS` 全部内置函数，**所有函数开箱即用，不需要 `import` 导入，也永远不需要手动释放内存（没有 `releaseNode` / `image.release`）**。
> - 坐标全部采用 **iOS 逻辑点 (`pt`)**，并自带跨分辨率自适应与微随机抖动防风控，同一套脚本可在 **iPhone 7 (`375×667`)**、**iPhone 6s Plus (`414×736`)**、**iPhone 16 Pro Max (`440×956`)** 上通用。
> - 你也可以直接在电脑浏览器双击打开同目录下的 **[API_MANUAL.html](./API_MANUAL.html)**，支持**输入中文或英文实时搜索函数 + 一键复制实例代码**。

---

## 快速目录

1. [点击与手势操作（点文字、点ID、点第N个、双击、长按）](#1-点击与手势操作)
2. [相对方位定位（点左边/右边/下边、读取正下方粉丝数）](#2-相对方位定位)
3. [等待、判断与读取文字（等页面加载、多分支判断、提取全屏文字）](#3-等待判断与读取文字)
4. [高级节点选择器 `node()` 与 `withSnapshot` 锁帧极速查询](#4-高级节点选择器与锁帧提速)
5. [滑动、刷视频、打字输入与剪贴板秒粘贴](#5-滑动刷视频输入与剪贴板)
6. [高速找图与截图（`Accelerate` 毫秒级跨分辨率找小图）](#6-高速找图与截图)
7. [文字识别 OCR（支持滤色去背景）与找色/比色](#7-文字识别-ocr-与图色查找)
8. [App 启动关闭、相册导入/清理、苹果 7 防杀后台与设备状态](#8-app-控制相册与苹果-7-保活)
9. [TikTok 专属套件、代理 IP 防封自检、谷歌 2FA 验证码与随机话术](#9-tiktok-套件ip-自检2fa-与随机话术)
10. [本地文件读写、账号队列、去重库、持久化存储与 HTTP 请求](#10-文件账号队列存储与-http)
11. [多 JS 文件模块化 `require`、自动消弹窗与防卡死状态机](#11-多文件模块化消弹窗与状态机)
12. [综合实战模板：30 行写出防封号 TikTok 自动化任务](#12-综合实战完整示例)
13. [附录：看看还缺什么？可按需增补的高阶函数清单](#13-待增补候选函数清单)

---

## 1. 点击与手势操作

所有点击函数在命中控件后，都会在控件安全范围内**自动加入微小的随机坐标偏移和拟人按压时长（36~76ms）**，拒绝死板机械点击。

| 函数写法 | 通俗说明 | 参数说明 | 返回值 |
| :--- | :--- | :--- | :--- |
| `click(target, timeoutMs?)` | **最常用**：按包含的文字（或节点/选择器）查找并点击 | `target`: 文字/选择器/节点；`timeoutMs`: 最多等几毫秒（默认 `3000`） | `boolean` (成功 `true` / 失败 `false`) |
| `click(x, y)` | 点击屏幕指定 `(x, y)` 坐标（自带轻微防检测随机抖动） | `x`, `y`: 逻辑坐标数字 | `boolean` |
| `clickExact(text, timeoutMs?)` | **精确匹配文字**并点击（文字必须一字不差才点，防误触） | `text`: 完整文字；`timeoutMs`: 默认 `3000` | `boolean` |
| `clickId(id, timeoutMs?)` | **按无障碍 ID 点击**（不受手机系统语言是英文还是中文影响，最稳） | `id`: 控件 `identifier`；`timeoutMs`: 默认 `3000` | `boolean` |
| `clickAt(target, index, timeoutMs?)` | 页面有多个同名按钮时，**点第几个**（支持 `-1` 点最后一个） | `index`: `0` 代表第1个，`1` 第2个，`-1` 最后一个 | `boolean` |
| `clickIf(target)` | **0 等待顺手点**：当前画面有就点一下，没有立刻跳过绝不等待 | `target`: 文字或选择器 | `boolean` |
| `clickAny(targets)` | **多选一点击**：传入文字数组，画面上出现其中任意一个就点掉 | `targets`: 字符串数组，如 `["Skip", "跳过"]` | `boolean` |
| `smartClick(text, timeoutMs?)` | **节点 + OCR 双重兜底点击**：先找原生节点，找不到自动用 OCR 识字点击（专治网页/游戏按钮） | `text`: 目标文字；`timeoutMs`: 默认 `3000` | `boolean` |
| `longClick(target, durationMs?)` | **长按控件**（比如长按视频弹出“不感兴趣/保存”） | `target`: 文字/选择器/节点；`durationMs`: 默认 `800` | `boolean` |
| `longClick(x, y, durationMs?)` | **长按指定坐标** | `x, y`: 坐标；`durationMs`: 默认 `800` | `boolean` |
| `doubleTap(x?, y?)` | **双击屏幕**（不传坐标则在视频中心安全区随机双击点赞） | `x?, y?`: 可选坐标 | `boolean` |
| `gesture.tapNorm(nx, ny, ms?)` | **按屏幕百分比坐标点击**（`0.0 ~ 1.0`，无视任何机型分辨率差异） | `nx`: 横向比例（`0.5` 为正中），`ny`: 纵向比例 | `boolean` |

### 实例代码
```javascript
// 1. 等待最多 3 秒点击包含 "Profile" 的按钮
click("Profile");

// 2. 精确点击 "Log in"（不会误点到 "Log in with Google"）
clickExact("Log in", 5000);

// 3. 列表里有好几个 "Follow" 按钮，点击第 1 个（索引 0）和最后 1 个（索引 -1）
clickAt("Follow", 0);
clickAt("Follow", -1);

// 4. 顺手关广告/提示：有 "Not Now" 就点，没有直接往下走（耗时 0 等待）
clickIf("Not Now");
clickAny(["Skip", "Got it", "Close", "以后再说"]);

// 5. 遇到 H5 网页或自绘无节点按钮，用双擎兜底点击
smartClick("Claim Reward", 4000);

// 6. 在屏幕正中间偏下位置（宽 50%，高 80%）按比例点一下，任何苹果机型位置都一致
gesture.tapNorm(0.5, 0.8);
```

---

## 2. 相对方位定位

写脚本经常遇到：**开关/按钮本身没有文字，但左边写着“允许陌生人私信”**；或者**粉丝数字每次都在变，但它永远在 `"Followers"` 这个词的正下方**。用方位函数一行就能搞定，不用算坐标！

| 函数写法 | 通俗说明 | 返回值 |
| :--- | :--- | :--- |
| `clickRightOf(anchor, filter?)` | 点击 `anchor`（锚点元素）**正右侧**最近的控件 | `boolean` |
| `clickLeftOf(anchor, filter?)` | 点击 `anchor` **正左侧**最近的控件 | `boolean` |
| `clickBelow(anchor, filter?)` | 点击 `anchor` **正下方**最近的控件 | `boolean` |
| `clickAbove(anchor, filter?)` | 点击 `anchor` **正上方**最近的控件 | `boolean` |
| `clickNear(anchor, filter?, maxDistPt?)` | 点击距离 `anchor` **最近**的匹配控件（默认半径 `360pt`） | `boolean` |
| `readBelow(anchor, filter?)` | **读取 `anchor` 正下方控件的文字**（采集粉丝数、获赞数神器！） | `string` (没找到返回 `""`) |
| `readRightOf(anchor, filter?)` | **读取 `anchor` 正右侧控件的文字**（读取表单右侧当前设置值） | `string` |
| `findRightOf / findLeftOf / findBelow / findAbove / findNear` | 只查找方位上的那个节点对象并返回，不执行点击 | `UINodeObject \| null` |

### 实例代码
```javascript
// 1. 在粉丝列表里，精准点击 "@john_doe" 这一行右边的 "Follow" 按钮
clickRightOf("@john_doe", "Follow");

// 2. 在设置页，点击 "Private account" 文字右边的 Switch 开关控件
clickRightOf("Private account", "Switch");

// 3. 在博主主页，直接读取 "Followers" 和 "Likes" 下面的真实数字！
const followers = readBelow("Followers");
const likes = readBelow("Likes");
log("该博主粉丝数:", followers, "获赞数:", likes);
```

---

## 3. 等待、判断与读取文字

| 函数写法 | 通俗说明 | 返回值 |
| :--- | :--- | :--- |
| `exists(target)` | 判断当前屏幕上**有没有**这个文字或选择器（不等待，立即返回） | `boolean` |
| `existsId(id)` | 判断当前屏幕上**有没有**这个无障碍 ID | `boolean` |
| `wait(target, timeoutMs?)` | 等待目标出现（默认等 5 秒），出现立刻返回该节点，超时返回 `null` | `UINodeObject \| null` |
| `waitExact(text, timeoutMs?)` | 等待精确匹配的文字出现（默认等 5 秒） | `UINodeObject \| null` |
| `waitId(id, timeoutMs?)` | 等待指定 ID 的控件出现（默认等 5 秒） | `UINodeObject \| null` |
| `waitAny(targets, timeoutMs?)` | **多路分支等待**：同时等好几个界面标志词，谁先出现就返回谁的名字！ | `string \| null` |
| `waitAll(targets, timeoutMs?)` | 等待数组中**所有文字同时出现**在屏幕上 | `boolean` |
| `waitGone(target, timeoutMs?)` | **等待某元素消失**（例如等 `"Uploading..."` 或加载圈消失后再下一步，默认等 8 秒） | `boolean` |
| `readText(target, timeoutMs?)` | 读取目标元素的文字（如果是输入框，优先返回里面已输入的真实文本） | `string` |
| `findAllTexts(target?)` | 提取当前屏幕（或指定选择器）所有去重后的可见文本数组 | `string[]` |
| `countNodes(target)` | 统计当前屏幕上匹配该条件的元素有几个 | `number` |

### 实例代码
```javascript
// 1. 点完登录按钮后，可能会进主页、可能弹验证码、也可能提示密码错误——用 waitAny 一招分流！
clickExact("Log in");
const scene = waitAny(["For You", "Verify to continue", "Incorrect account or password"], 12000);

if (scene === "For You") {
  log("登录成功，已进入推荐流！");
} else if (scene === "Verify to continue") {
  log("弹出滑块验证，请求人工处理...");
  requestHuman("登录遇到滑块验证码");
} else if (scene === "Incorrect account or password") {
  log("账号或密码错误！");
} else {
  log("12 秒超时未响应");
}

// 2. 发布视频时，等待 "Posting..." 进度条彻底消失（最多等 60 秒）
if (waitGone("Posting", 60000)) {
  log("视频发布完成！");
}

// 3. 把当前页面所有看得到的文字抓出来打印
log("页面全部文字:", findAllTexts());
```

---

## 4. 高级节点选择器与锁帧提速

当页面结构复杂，单纯靠文字不好区分时，可以用 `node()` 进行多条件组合筛选；当需要连续判断很多条件时，用 `withSnapshot()` 锁帧提速。

### 4.1 链式选择器 `node()` 支持的所有条件
- `.type("Button")`：按控件类型过滤（常用类型：`Button`、`StaticText`、`TextField`、`SecureTextField`、`SearchField`、`TextView`、`Switch`、`Image`、`Cell`、`ScrollView`、`Alert`）
- `.text("精确文字")` / `.textContains("包含文字")` / `.textMatches("^\\d+(\\.\\d+)?[KM]$")`（正则匹配，如匹配 `12.5K` 点赞数！）
- `.id("精确ID")` / `.idContains("包含ID")`
- `.boundsInside(x, y, width, height)`：只在这个屏幕矩形区域内找（例如只在底部导航栏找）
- `.enabled(true)` / `.selected(true)` / `.visible(true)` / `.includeOffscreen()`（包含滑出屏幕外的隐藏节点）
- `.maxDepth(24)` / `.includeSystemAlerts(true)`
- **查询执行方法**：`.findOne(timeoutMs?)`、`.findAll()`、`.exists()`、`.waitGone(timeoutMs)`

### 4.2 查到的节点对象 `el` 可以做什么？
- 属性：`el.text`、`el.label`、`el.title`、`el.value`、`el.id`、`el.type`、`el.bounds` (`{ x, y, width, height, centerX, centerY }`)
- 关系树导航：`el.parent()`（找父容器）、`el.children()`（找所有子元素）
- 动作：`el.click()`、`el.longClick(800)`、`el.performClick()`（不走物理坐标，直接发底层无障碍点击指令）、`el.setText("内容")`、`el.ocr()`（只对这一个控件框内部做截图识字！）

### 4.3 `withSnapshot(fn)` 锁帧极速批处理（苹果 7 提速神器）
```javascript
// 不用 withSnapshot 时：下面 4 个判断会跨进程抓 4 次树 + 截 2 次屏（耗时 ~350ms）
// 套上 withSnapshot 后：全程只抓 1 次树、截 1 次屏，内存里瞬间比对完（总耗时仅 ~65ms）！
withSnapshot(() => {
  if (exists("LIVE") || exists("Sponsored")) {
    log("遇到直播或广告，直接划走");
    nextVideo();
  } else if (existsImage("follow_plus.png") && chance(0.2)) {
    clickImage("follow_plus.png", 0);
  }
});

// 调整全局抓树参数（如果页面列表极长导致抓树慢，可调小 maxChildren 提速）
setTreeOptions({ maxDepth: 24, maxChildren: 60 });

// 高级链式查询示例：查找屏幕右侧区域所有形如 "12.3K" 或 "856" 的数字按钮
const rightBtns = node()
  .type("Button")
  .boundsInside(device.width * 0.78, device.height * 0.3, device.width * 0.22, device.height * 0.55)
  .textMatches("^[0-9.]+[KMB]?$")
  .findAll();

log("右侧互动栏找到按钮数:", rightBtns.length);
```

---

## 5. 滑动、刷视频、输入与剪贴板

所有内置滑动均采用 **二阶贝塞尔微弧度曲线 + 缓入缓出加减速**，模拟真人拇指划屏轨迹，绝非机械直线。

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `nextVideo()` / `prevVideo()` | **短视频专用**：拟人上划刷下一条视频 / 下划回看上一条 |
| `swipeUp(ratio?, durationMs?)` | 向上滑动（`ratio` 默认 `0.52` 即滑半屏） |
| `swipeDown(ratio?, durationMs?)` | 向下滑动 |
| `swipeLeft(ratio?, durationMs?)` | 向左滑动（如左滑进入博主主页） |
| `swipeRight(ratio?, durationMs?)` | 向右滑动 |
| `back()` | **iOS 侧滑返回**：从屏幕最左边缘向右划动返回上一级页面 |
| `swipe(x1, y1, x2, y2, durationMs?)` | 自定义起点 `(x1, y1)` 到终点 `(x2, y2)` 拟人曲线滑动 |
| `gesture.swipeNorm(nx1, ny1, nx2, ny2, ms?)` | 按 `0~1` 屏幕比例滑动（跨机型完全一致） |
| `scrollClick(target, maxSwipes?)` | **边上滑边找并点击**：最多上滑 `maxSwipes` 屏（默认 5 屏），找到即点 |
| `scrollWait(target, maxSwipes?)` | 边上滑边找，找到后返回节点对象不点击 |
| `input(text)` / `input(target, text)` | 向当前焦点框打字 / 先点击 `target` 输入框再打字（支持中文和 Emoji） |
| `paste(text)` / `paste(target, text)` | **秒粘贴长文案**：写入剪贴板并自动触发粘贴菜单，失败自动回退键盘输入 |
| `clearInput(target?)` | **一键清空输入框**：自动点叉号清除，没有叉号自动发退格删干净 |
| `setClipboard(text)` / `getClipboard()` | 设置系统剪贴板文本 / 读取系统剪贴板文本 |

### 实例代码
```javascript
// 1. 在系统设置或长列表里，自动往下翻页找到 "Language & Region" 并点进去
scrollClick("Language & Region", 6);

// 2. 先清空搜索框旧内容，再输入新关键词搜索
clearInput("Search");
input("Search", "home workout");

// 3. 发评论或填个人简介时，长段带标签和 Emoji 的文案直接用 paste 秒粘
paste("Add comment...", "This routine saved my back! 🔥💪 #fitness #fyp");

// 4. 刷完详情页，左边缘右滑返回上一页
back();
```

---

## 6. 高速找图与截图

遇到**完全没有文字、也没有无障碍 ID 的纯图标/游戏画面/特效贴纸**时，直接用 `Accelerate` 硬件找图（全屏仅需 **2~7 毫秒**，支持 PNG 透明背景镂空匹配，自动跨 `@2x` 苹果 7 与 `@3x` 16 Pro Max 缩放适配）。

> **如何获取小图模板？**
> 电脑浏览器打开手机 Web Studio (`http://手机IP:8900`)，点击左上角 **`✂️ 截小图`**，鼠标在画面上框选图标保存即可！或者在本地工程放好 `.png` 图片，用 VS Code 运行时会自动上传。

| 函数写法 | 通俗说明 | 返回值 |
| :--- | :--- | :--- |
| `clickImage(tpl, timeoutMs?, opts?)` | **最常用找图点击**：等待小图出现（默认 3 秒）并在图标范围内拟人随机偏移点击 | `boolean` |
| `findImage(tpl, opts?)` | 单次查找小图位置，找不到返回 `null` | `{ x, y, width, height, centerX, centerY, score, scale } \| null` |
| `findAllImages(tpl, opts?)` | 找出屏幕上**所有**匹配该小图的位置列表（按相似度从高到低排序） | `ImageMatchResult[]` |
| `existsImage(tpl, opts?)` | 判断屏幕上当前有没有这张小图 | `boolean` |
| `waitImage(tpl, timeoutMs?, opts?)` | 等待小图出现并返回坐标结果（默认等 4 秒） | `ImageMatchResult \| null` |
| `screenshot(savePath?, region?, quality?)` | 截取全屏或局部 `[x, y, w, h]` 保存到手机沙盒 `data/` 目录（存为 `.png` 可直接当模板用） | `{ ok, path, widthPt, heightPt }` |

- **`opts` 可选配置项**：`{ region: [x, y, w, h], threshold: 0.82, limit: 8, multiScale: true }`（传 `region` 限定只在屏幕某块区域找，速度还能再快 5 倍！）。

### 实例代码
```javascript
// 1. 等待最多 3 秒并点击小图图标
clickImage("gift_box.png");

// 2. 限定只在屏幕右上角区域查找关闭叉号（阈值 0.85），等待 1.5 秒
clickImage("close_x.png", 1500, {
  region: [device.width * 0.7, 0, device.width * 0.3, 160],
  threshold: 0.85
});

// 3. 找出评论区当前屏幕所有灰色的点赞小爱心，逐个点击
const hearts = findAllImages("gray_heart.png", { threshold: 0.84, limit: 5 });
for (const h of hearts) {
  log(`点亮爱心 @ (${h.centerX}, ${h.centerY}), 相似度=${h.score}`);
  click(h.centerX, h.centerY);
  sleepRandom(600, 1200);
}

// 4. 异常出错时截一张现场高清图留存排查
screenshot("errors/login_fail.jpg");
```

---

## 7. 文字识别 OCR 与图色查找

### 7.1 Apple Vision 硬件 OCR（含滤色去背景大招）

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `setOcrLang(langs)` | 设置识别语言。**英文业务强烈建议开头加 `setOcrLang(["en-US"])`**，又快又省内存；中英混排传 `["zh-Hans", "en-US"]` |
| `setOcrMode("fast" \| "accurate")` | **苹果 7 必开 `setOcrMode("fast")`**（约 90ms 极速完成）；需要识别极小模糊字时用 `"accurate"` |
| `ocrClick(text, timeoutMs?, opts?)` | 等待画面出现某段文字并直接点击它（默认等 3 秒） |
| `ocrFind(text, timeoutMs?, opts?)` | 查找画面上的文字并返回 `{ text, confidence, bounds }` |
| `ocrAll(regionOrOpts?)` | 识别全屏或指定区域的所有文字列表 |

### 7.2 单点取色、比色与多点找色（4 字节零内存浪费）

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `getColor(x, y)` | 读取 `(x, y)` 点的十六进制颜色，如 `"#FE2C55"`（底层仅裁剪解码 1 个像素 = 4 字节！） |
| `matchColor(x, y, hex, sim?)` | 判断 `(x, y)` 点的颜色是否等于 `hex`（相似度 `sim` 默认 `0.92`） |
| `findColor(hex, region?, sim?)` | 在全屏或 `region` (`[x,y,w,h]`) 内寻找某种颜色的坐标 `{ x, y }` |
| `findColors(firstHex, offsets, region?, sim?)` | **多点找色**：支持数组 `[[dx, dy, "#RRGGBB"], ...]` 或触动/大漠风格字符串 `"10|0|#FFFFFF,0|12|#FE2C55"` |
| `clickColor(hex, region?, sim?)` | 找到指定颜色并点击 |

### 实例代码
```javascript
// 苹果 7 推荐开头设置极速英文 OCR
setOcrLang(["en-US"]);
setOcrMode("fast");

// 1. 识别并点击画面上的 "Spin Now" 抽奖按钮
ocrClick("Spin Now", 4000);

// 2. 【滤色二值化 OCR】：视频背景五颜六色看不清字？指定只提取纯白色 (#FFFFFF) 字幕识别！
const subtitles = ocrAll({
  region: [20, device.height * 0.55, device.width - 40, 180],
  color: "#FFFFFF",
  tolerance: 40,
  mode: "fast"
});
log("提取到的视频白字字幕:", subtitles.map(x => x.text));

// 3. 检查点赞心形位置是不是已经变成了 TikTok 红色 (#FE2C55)
if (matchColor(348, 432, "#FE2C55", 0.90)) {
  log("该视频已经是已点赞状态");
}

// 4. 多点找色（兼容主流取色器偏移格式）
const pt = findColors("#FE2C55", "6|0|#FE2C55,3|8|#FFFFFF", [300, 350, 75, 200], 0.9);
if (pt) click(pt.x, pt.y);
```

---

## 8. App 控制、相册与苹果 7 保活

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `openApp(nameOrBundleId, waitMs?)` | 启动应用（可直接写别名：`"tiktok"`, `"tiktok_studio"`, `"capcut"`, `"shadowrocket"`, `"stash"`, `"singbox"`, `"instagram"`, `"youtube"`, `"facebook"`, `"whatsapp"`, `"telegram"`, `"x"`, `"gmail"`, `"outlook"`, `"discord"`, `"reddit"`, `"safari"`, `"appstore"`, `"settings"`, `"photos"`，或任意包名） |
| `killApp(nameOrBundleId)` | 强制关闭应用后台进程 |
| `restartApp(nameOrBundleId, waitMs?)` | 先强杀再重开应用（默认重开后等 2.5 秒） |
| `app.currentBundleId()` | 获取当前前台正在运行的应用信息 |
| `openLink(url, waitMs?)` | 调用系统打开网址或 DeepLink Scheme 链接 |
| `home()` / `lock()` / `vibrate()` | 按下 Home 键回桌面 / 锁屏 / 让手机震动一下报警 |
| `saveToAlbum(src)` | **素材入相册**：支持直接传 `https://.../v.mp4` 网络视频链接、沙盒 `data/` 文件路径或 Base64 图片，自动下载存入系统相册！ |
| `cleanAlbum(keepLastN?)` | **苹果 7 防爆存储必加**：精准删除脚本之前通过 `saveToAlbum` 导入相册的历史视频，传 `2` 表示只留最近 2 个，传 `0` 全删（**绝不会删手机里原本的个人照片**）！ |
| `keepAlive({ audio: true, location: true })` | **苹果 7 双重防杀后台**：开启 2.5s 自动复活混音 + 零耗电基站双保险保活，防 TikTok 直播间抢麦把后台挂起 |
| `setPowerSave(true)` | **挂机省电防烫**：自动把手机屏幕亮度降到 2% 且禁止息屏，传 `false` 恢复原亮度 |
| `device.health()` / `gc()` | 查看实时内存占用 (`footprintMB`)、剩余可用内存、电量、温度 / `gc()` 主动触发内存垃圾回收 |
| `device.width` / `device.height` / `device.scale` | 当前手机屏幕逻辑宽、高、像素倍率、机型代号 `device.machine`、是否 2GB 老机型 `device.isLowMemoryDevice` |

### 实例代码
```javascript
// 苹果 7 长期挂机脚本标准开头三件套：
keepAlive({ audio: true, location: true }); // 双重防杀后台
setPowerSave(true);                         // 降亮度防机身发烫

// 1. 先开小火箭确认节点，再启动 TikTok
openApp("shadowrocket", 2000);
home();
openApp("tiktok", 3500);

// 2. 下载远程待发布视频到系统相册，发完后清理旧视频防 16G/32G 手机爆满
if (saveToAlbum("https://cdn.example.com/videos/clip_01.mp4")) {
  log("视频已存入系统相册，准备在 TikTok 选相册发布...");
  // ...执行发布点击流程...
  cleanAlbum(1); // 只保留最新 1 条，历史脚本导入的视频全部自动删掉释放空间！
}

// 3. 巡检手机健康度：如果机身严重发烫，主动歇 60 秒降温保护电池和主板
const hp = device.health();
log(`当前占用内存: ${hp.footprintMB}MB, 电量: ${hp.battery}%, 温度: ${hp.thermalState}`);
if (hp.thermalState === "serious" || hp.thermalState === "critical") {
  killApp("tiktok");
  gc();
  log("机身温度过高，暂停冷却 60 秒...");
  sleep(60000);
}
```

---

## 9. TikTok 套件、IP 自检、2FA 与随机话术

### 9.1 `tiktok.*` 快捷动作与原生秒跳（不绕浏览器，直接唤起对应内页）

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `tiktok.autoGuard(extraWords?)` | 一键开启后台弹窗守护：自动点掉 `Allow`, `Not Now`, `Skip`, `Got it`, `Later` 等系统与应用弹窗 |
| `tiktok.open()` / `tiktok.kill()` / `tiktok.restart()` | 打开 / 强退 / 重启 TikTok（自动兼容全球版 `musically` 与亚太版 `Trill`） |
| `tiktok.watch(minSec, maxSec)` | 拟人随机观看 `minSec ~ maxSec` 秒 |
| `tiktok.next()` / `tiktok.prev()` / `tiktok.like()` | 刷下一条 / 回看上一条 / 视频安全区随机坐标拟人双击点赞 |
| `tiktok.jumpProfile(userOrUid)` | **秒跳博主主页**：支持传 `@username` 或纯数字 `UID`（数字 UID 走原生 `snssdk` 协议瞬跳） |
| `tiktok.jumpVideo(videoId)` | **原生协议秒跳指定视频页**（如跳到自己主号刚发的视频底下做互动加热） |
| `tiktok.jumpTag(hashtag)` | **秒跳指定话题标签页**（如 `"fitness"`） |
| `tiktok.comment(spintaxTemplate)` | 自动点开评论区 -> 展开随机话术 -> 粘贴并点击发送 |

### 9.2 代理 IP 防掉线熔断、谷歌 2FA 验证码与拟人随机工具

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `ensureCountry("US")` | **保号铁律**：多线路检测当前手机真实出口 IP 国家，如果不是 `"US"`（或数组 `["US", "CA"]`），**立即震动报警并强行中止脚本**，绝不在掉代理状态下打开 TikTok！ |
| `checkIP()` | 返回当前出口详情 `{ ok, ip, country, region, city, isp }` |
| `totpFresh(base32Secret, minSec?)` | **防过期 2FA 谷歌验证码**：输入账号的 2FA 密钥直接算出 6 位动态码；如果当前验证码剩不到 4 秒就要刷新了，会**自动等跳出下一轮新码再返回**，彻底杜绝刚输完第 5 位码就过期报错！ |
| `spintax(template)` | **防重评论话术生成器**：`"{Love| really like} this {video|vibe}! {🔥|❤️|👏}"` 每次随机组合出不重样的句子 |
| `chance(0.15)` | 概率骰子：`chance(0.15)` 代表 **15% 的概率返回 `true`**（用于模拟真人随机点赞/随机评论） |
| `sleep(ms)` / `sleepRandom(minMs, maxMs)` | 固定休眠 / 在 `minMs ~ maxMs` 毫秒之间随机停顿（等待期间可被停止按钮随时打断，且会自动触发消弹窗守护） |
| `randInt(min, max)` / `randomChoice(arr)` / `randomString(len)` | 随机整数 / 从数组随机抽一个元素 / 生成随机字母数字字符串 |

### 实例代码
```javascript
// 1. 开跑前先验明正身：必须是美国出口 IP 才允许启动 TikTok！
const net = ensureCountry("US");
log("代理检测通过，当前出口 IP:", net.ip, "城市:", net.city);

// 2. 登录带 2FA 双重验证的账号：再也不用去网页查 6 位动态码了！
const code6 = totpFresh("JBSWY3DPEHPK3PXP");
input("Enter 6-digit code", code6);

// 3. 秒跳指定视频并发送不重样的随机评论
tiktok.open();
tiktok.jumpVideo("7358123456789012345");
tiktok.watch(5, 9);
if (chance(0.35)) {
  tiktok.like();
  tiktok.comment("{Awesome|Amazing|So cool} {content|edit|work}! {🔥|🙌|💯}");
}
```

---

## 10. 文件、账号队列、存储与 HTTP

所有 `fs.*` 文件均安全存放在手机沙盒 `Documents/data/` 目录下（电脑上可用 `.\iauto.cmd data push / pull` 或 Web Studio 随时上传下载）。

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `fs.popLine(path)` | **批量切号/发帖神器**：读取文件第 1 行并**自动把这一行从文件里删掉**（所有行取空后返回 `null`） |
| `fs.addUnique(path, item)` | **防重关注/私信神器**：如果 `item`（如 `"@lily"`）不在文件里，就追加进去并返回 `true`；如果以前已经记录过了，直接返回 `false` |
| `fs.hasItem(path, item)` | 检查文件里是否已经包含某一行记录 |
| `fs.appendCSV(path, rowArray)` | 追加一行数据到 `.csv` 表格（电脑拉回来直接用 Excel 打开看采集报表！） |
| `fs.readLines(path)` / `fs.writeLines(path, arr)` / `fs.appendLine(path, line)` | 按行数组读取 / 写入多行 / 追加单行 |
| `fs.readJSON(path, defaultVal)` / `fs.writeJSON(path, obj)` | 直接读写 JSON 对象配置文件 |
| `fs.read(path)` / `fs.write(path, str)` / `fs.exists(path)` / `fs.remove(path)` / `fs.list(dir?)` | 基础文本读写、判断存在、删除、列出目录文件名 |
| `storage.set(key, val)` / `storage.get(key, defaultVal?)` | 轻量级本地键值永久存储（记住上次跑到第几个任务等） |
| `http.get(url, headers?, timeoutMs?)` | 同步发送 GET 请求，返回 `{ ok, status, body, error? }`（对接自己的接码 API / 文案接口超简单，不用写 `async/await`！） |
| `http.postJSON(url, dataObj, headers?, timeoutMs?)` | 同步发送 POST JSON 请求，返回 `{ ok, status, body, error? }` |

### 实例代码
```javascript
// 1. 从 accounts.txt 队列里取一个待登录账号（格式：账号----密码----2FA密钥）
const rawLine = fs.popLine("accounts.txt");
if (!rawLine) abort("账号队列已全部跑完！");
const [username, password, secret2fa] = rawLine.split("----");

// 2. 采集同城或竞品粉丝时，自动去重并写入 Excel CSV 报表
const targetUser = "@fitness_coach_mike";
if (fs.addUnique("collected_users.txt", targetUser)) {
  tiktok.jumpProfile(targetUser);
  const fans = readBelow("Followers");
  fs.appendCSV("leads_report.csv", [targetUser, fans, new Date().toISOString()]);
  log("成功采集新博主:", targetUser, fans);
} else {
  log("跳过已采集过的老熟人:", targetUser);
}

// 3. 一行同步请求你自己的后端 API 拿今日文案（无需写复杂的 Promise / async）
const res = http.postJSON("https://api.myserver.com/get-caption", { niche: "pets" });
if (res.ok) {
  const data = JSON.parse(res.body);
  log("拿到云端文案:", data.caption);
}
```

---

## 11. 多文件模块化、消弹窗与状态机

当项目变大时，可以把代码拆成多个 `.js` 文件，用 `require("./xxx")` 互相调用；用 `runFlow` 状态机防止任何意外界面把脚本卡死。

| 函数写法 | 通俗说明 |
| :--- | :--- |
| `require("./sub/helper")` | 导入另一个 `.js` 模块导出的函数/对象（支持 `./` 与 `../` 多层目录） |
| `autoDismiss(wordsArray)` | 注册全局弹窗监控，在 `sleep` / `wait` 期间遇到包含这些词的按钮自动点掉 |
| `watcher.register(name, selector, fn)` | 自定义高级守护规则（当某个选择器出现时自动执行回调 `fn(node)`） |
| `runFlow(rules, options)` | **防卡死状态机**：不断检测当前处于哪个页面并执行对应动作；如果超过 `stuckTimeoutMs`（默认 45 秒）卡在未知页面，自动触发 `onStuck` 重启 App 自愈！ |
| `retry(times, intervalMs, fn)` | 失败自动重试 `times` 次，某次返回真值则立即成功返回 |
| `defineConfig(defaults, namespace?)` | 定义脚本参数（自动合并默认值、本地存储、以及后期云控服务器远程下发的动态配置！） |
| `requestHuman(reason, timeoutMs?)` | **人工打码接管**：遇到搞不定的验证码时暂停脚本，把画面推给云控端（并在手机端显示恢复按钮），人工滑完点恢复即继续往下跑！ |
| `reportCloud(eventName, dataObj)` | 向自建云控服务器实时汇报业务事件（如涨粉数、封号告警） |
| `status(text)` / `log(...)` / `abort(reason)` / `isStopped()` | 更新悬浮窗与状态提示 / 打印日志 / 报错震动停止脚本 / 判断用户是否点了停止 |

### 多文件拆分实例
**文件 1：`utils/guard.js`**
```javascript
// 导出公共检查函数
exports.preflightCheck = function (country) {
  keepAlive({ audio: true, location: true });
  setOcrLang(["en-US"]);
  setOcrMode("fast");
  return ensureCountry(country);
};
```

**文件 2：`main.js`**
```javascript
const { preflightCheck } = require("./utils/guard");

// 本地单机跑使用这里的默认值；上云控服务器后可在网页后台动态覆盖这些参数！
const cfg = defineConfig({
  country: "US",
  maxVideos: 20,
  likeRate: 0.15
});

preflightCheck(cfg.country);
tiktok.autoGuard();
tiktok.open();

let watched = 0;

// 使用防卡死状态机跑主循环：哪怕 TikTok 闪退或卡加载，45 秒后也会自动重开自愈！
runFlow([
  {
    name: "验证码拦截",
    when: () => exists("Verify to continue"),
    action: () => {
      if (!requestHuman("遇到 TikTok 滑块验证码")) abort("等待人工验证超时");
    }
  },
  {
    name: "正常推荐流刷视频",
    when: () => exists("For You") || exists("Following"),
    action: () => {
      watched++;
      status(`正在养号 ${watched}/${cfg.maxVideos}`);
      tiktok.watch(6, 15);
      if (chance(cfg.likeRate)) tiktok.like();
      if (watched >= cfg.maxVideos) return "DONE"; // 返回 "DONE" 正常结束状态机
      tiktok.next();
    }
  }
], {
  maxSteps: 300,
  intervalMs: 600,
  stuckTimeoutMs: 45000,
  onStuck: () => {
    log("检测到卡在未知界面超过 45 秒，自动重启 TikTok 自愈！");
    tiktok.restart();
  }
});

status("今日养号圆满完成");
```

---

## 12. 综合实战完整示例（采集同行评论区活跃粉丝）

```javascript
// 目标：进入指定大 V 视频评论区，自动筛选并记录前 15 位评论用户，去重存入 CSV 表格
keepAlive({ audio: true, location: true });
setOcrLang(["en-US"]);
setOcrMode("fast");
ensureCountry("US");
tiktok.autoGuard();

tiktok.open();
tiktok.jumpProfile("khaby.lame");

// 点击主页第 1 个视频（左下方网格区域）
click(device.width * 0.2, device.height * 0.62);
sleepRandom(2000, 3000);

// 打开评论区
if (clickAny(["comments", "Comment"]) || clickImage("comment_icon.png", 2000)) {
  sleepRandom(1500, 2200);
  let savedCount = 0;

  for (let page = 0; page < 5 && savedCount < 15 && !isStopped(); page++) {
    // 提取当前评论区所有文本
    const texts = findAllTexts();
    for (const t of texts) {
      if (t.startsWith("@") && t.length > 3 && fs.addUnique("comment_users.txt", t)) {
        fs.appendCSV("active_fans.csv", [t, "khaby.lame", new Date().toLocaleString()]);
        savedCount++;
        log(`已收录活跃粉丝 [${savedCount}]:`, t);
      }
    }
    swipeUp(0.45);
    sleepRandom(1000, 1800);
  }
}
status("采集完成");
```

---

## 13. 待增补候选函数清单（供你检阅点菜！）

以上 **1~11 章的所有函数均已在当前 `v0.4.0` 中 100% 实现完毕**。
接下来我们准备改造 **「VS Code 选择文件夹工程模式 + `.iapkg` 脚本打包 + 手机端脚本应用中心」** 时，你可以看看下面这些在商业脚本里常见的扩展函数，**有哪些是你需要的，直接告诉我编号或补充你的想法，我一次性全给你封进去**：

1. **【必加】脚本包 UI 界面与弹窗交互 (`ui.*`)**：
   - `ui.getConfig()` / `ui.set(key, val)`：读取/修改手机端脚本参数设置界面的表单值（输入框、下拉框、开关、多选框）
   - `ui.alert("提示", "任务已完成")` / `ui.confirm("确认清空数据？")` / `ui.prompt("请输入卡密")`：在手机屏幕上直接弹出原生交互对话框
2. **加密、签名与编码工具 (`crypto.*`)**（对接第三方接码平台、打码平台、发卡网 API 验签常用）：
   - `crypto.md5(str)`、`crypto.sha1(str)`、`crypto.sha256(str)`、`crypto.hmacSHA256(str, key)`
   - `crypto.base64Encode(str)` / `crypto.base64Decode(str)`、`crypto.aesEncrypt(str, key)` / `crypto.aesDecrypt(str, key)`
3. **二维码/条形码极速识别与图片裁剪 (`vision.*`)**：
   - `scanQRCode(region?)`：利用 iOS 原生 `Vision` 毫秒级识别屏幕上的二维码内容（扫码登录/加好友常用，0 体积增量）
   - `cropImage(srcPath, [x, y, w, h], savePath)`：在脚本里动态裁剪图片、加随机微噪点/改 MD5（**TikTok 视频/图片搬运去重伪原创神器**！）
4. **复杂轨迹拖动与双指手势 (`gesture.*`)**：
   - `swipePath([[x1,y1], [x2,y2], [x3,y3], ...], durationMs)`：按多点自定义仿真轨迹拖动（**过滑块拼图验证码专用**！）
   - `pinchIn()` / `pinchOut()`：双指捏合缩小 / 放大
5. **大文件流式下载与表单文件上传 (`http.*`)**：
   - `http.download(url, savePath, timeoutMs?)`：直接下载远程大文件/字库/脚本包到沙盒目录
   - `http.uploadFile(url, fieldName, filePath)`：把手机截好的验证码图直接上传给第三方打码平台（如图鉴/YesCaptcha）识别坐标！
6. **设备磁盘与网络快捷工具 (`device.*`)**：
   - `device.freeDiskMB()`（查询苹果 7 剩余可用存储空间 MB）、`device.wifiIP()`、`device.toggleAirplaneMode()`（自动下拉控制中心开关飞行模式切换 4G/5G 基站新 IP）
