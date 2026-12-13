# iAutoJS v0.3.0 全量极简英文 API 与 AI / VS Code 协同手册

> **设计原则**：**0 内存手动释放**（底层 `@autoreleasepool` 即时回收，适配 iPhone 6sP / 7 `2GB` 内存）、**全机型自适应分辨率**、**内置拟人防风控**、**无缝接入 VS Code + Codex / DeepSeek / Claude Code**。

---

## 一、 VS Code + AI（Codex / DeepSeek / Claude）自动写代码指南

1. **在 VS Code 中打开 `f:\ios自动化` 文件夹**：
   - 已安装的 **iAutoJS Studio** 插件会在编辑器右上角与底部状态栏显示 **`▶ Run iPhone` (`Alt+R`)**、**`■ Stop` (`Alt+S`)**、**`📸 Snap UI` (`Alt+I`)** 和 **`📲 Deploy`**。
   - 在 `scripts/` 目录下新建任何 `.js` 文件，自动享有 `types/iauto.d.ts` 全套英文函数补全与中文参数说明；敲 `ttwarm`、`ttip`、`ttflow`、`tt2fa` 可一键展开代码模板。
2. **让任何 AI 工具（Codex / Cline+DeepSeek / Claude Code）自动看真机写代码**：
   - 工作区已内置 `AGENTS.md`（Codex 规范）、`.clinerules`（Cline/DeepSeek 规范）、`CLAUDE.md`、`.mcp.json` 与 `.vscode/mcp.json`。
   - **MCP 配置路径**（若在全局 AI 客户端手动添加 stdio MCP）：
     - Command: `f:\ios自动化\.venv\Scripts\python.exe`
     - Args: `f:\ios自动化\tools\iauto_mcp_server.py`
   - **通用命令行模式**（任何有终端权限的 AI 均可直接调用）：
     - `.\iauto.cmd inspect --ocr`：抓取当前真机截图与高密度原生节点列表
     - `.\iauto.cmd eval "click('Profile')"`：单步试探执行极简动作
     - `.\iauto.cmd run scripts\my_task.js --clear-logs --wait 15`：推送试跑并收集日志
     - `.\iauto.cmd deploy scripts\my_task.js`：验证通过后保存到手机脱机脚本库
     - `.\iauto.cmd data push accounts.txt` / `.\iauto.cmd data pull report.csv`：同步账号表与采集报表

---

## 二、 全量极简英文 API 速查表

### 1. TikTok 专属高阶套件 (`tiktok.*`)
```javascript
setOcrLang(["en-US"]);                 // 6sP/7 必加：纯英文高速 OCR
ensureCountry("US");                   // 保号核心：断言代理出口为美国 IP，否则震动并终止脚本！
tiktok.autoGuard();                    // 一行自动点掉 Allow / Not Now / Skip / Got it 等弹窗

tiktok.open();                         // 启动 TikTok (自动兼容国际版 musically 与亚太版 Trill)
tiktok.restart();                      // 强退并重开 TikTok
tiktok.watch(6, 15);                   // 拟人随机观看 6 ~ 15 秒
tiktok.like();                         // 视频安全区随机坐标拟人双击点赞
tiktok.comment("{Nice|Great} {video|clip}! {🔥|❤️}"); // 自动打开评论区并发送 Spintax 随机话术
tiktok.next();                         // 拟人拇指微弧度上划下一条
tiktok.openProfile("khaby.lame");      // 直达指定博主主页
```

### 2. 多态点击、索引点击与相对方位定位
```javascript
click("Follow");                       // 模糊/包含匹配并拟人点击（默认等 3s）
clickExact("Log in");                  // 精确文本点击
clickId("search_btn");                 // 按无障碍 ID 点击（跨多国语言最稳）
clickAt("Follow", 2);                  // 页面有多个同名按钮时，点第 3 个（传 -1 点最后一个）
clickIf("Not now");                    // 0 等待瞬时点击（有就点，没有立刻跳过）
clickAny(["Skip", "Later", "Close"]);  // 命中任意一个立即点掉
smartClick("Claim");                   // 原生节点 (~80ms) + Vision OCR 无缝双擎兜底点击
longClick("video", 800);               // 长按节点或坐标
doubleTap();                           // 双击点赞

// 相对方位定位（专治无文字图标与列表同行按钮）
clickRightOf("@username", "Follow");   // 点某用户名右侧的 Follow 按钮
clickBelow("Bio");                     // 点某元素下方的控件
const fans = readBelow("Followers");   // 读取 "Followers" 正下方的粉丝数字！
```

### 3. 滑动、剪贴板秒粘贴、清空输入与系统相册导入
```javascript
nextVideo(); prevVideo();              // TikTok 拟人上下刷视频
swipeUp(); swipeDown(); swipeLeft(); swipeRight();
back();                                // iOS 屏幕左边缘右滑返回上一页
scrollClick("Log out", 6);             // 自动上滑最多 6 屏查找并点击

input("Search", "fitness");            // 点开输入框并键盘打字
paste("Add comment", "Long text #fyp");// 剪贴板极速粘贴（失败自动降级键盘输入）
clearInput("Search");                  // 一键清空输入框原有内容
setClipboard("hello"); getClipboard();

// 将网络视频/图片或 data/ 素材存入 iPhone 系统相册（供 TikTok 发作品选素材）
saveToAlbum("https://example.com/video1.mp4");
```

### 4. 2FA 谷歌验证码、账号队列与 CSV 采集报表 (`fs.*`)
```javascript
// 1. 原子弹出首行账号（自动从 accounts.txt 删除已取出的行，防重复登录）
const line = fs.popLine("accounts.txt"); // 格式示例: user:pass:JBSWY3DPEHPK3PXP
const [user, pass, secret2FA] = line.split(":");

// 2. 计算 6 位 2FA 动态码（若剩余有效时间 <=4 秒会自动等跳新码，绝不卡点过期！）
const code6 = totpFresh(secret2FA);

// 3. 已互动博主去重库 & CSV 报表导出
if (fs.addUnique("visited_users.txt", "@creator1")) {
  // 返回 true 代表首次遇到，执行关注或采集
  fs.appendCSV("leads.csv", ["@creator1", fans, checkIP().country]);
}
```

### 5. 多文件模块化 `require` 与防死锁状态机 `runFlow`
```javascript
const { preflight } = require("./helpers/tiktok_guard");
const cfg = defineConfig({ maxVideos: 30, likeRate: 0.15 });

runFlow([
  { name: "Popup", when: "Not Now", action: () => clickIf("Not Now") },
  { name: "Feed",  when: () => true, action: (_, step) => {
      tiktok.watch(5, 12);
      if (step >= cfg.maxVideos) return "DONE";
      tiktok.next();
    }
  }
], {
  maxSteps: 100,
  stuckTimeoutMs: 45000,               // 超过 45 秒卡死无响应自动自愈
  onStuck: () => tiktok.restart()
});
```
