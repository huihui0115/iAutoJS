# AGENTS.md — iAutoJS AI Automation Coding Protocol (Codex / DeepSeek / Claude / Universal Agents)

You are writing and testing **iOS JavaScript automation scripts** on the **iAutoJS v0.3.0** self-hosted native framework (jailbreak-free, TrollStore-free, single-IPA, supporting iPhone 6s Plus / iPhone 7 on iOS 15.x up to iPhone 16 Pro Max on iOS 27+).

## 1. Golden Workflow: Inspect First, Never Guess UI Selectors!

Whenever the user asks you to write, modify, or debug an automation script for TikTok or any iOS app:
1. **Inspect Live Screen & Native Nodes First**:
   - Via MCP tool: call `iauto_inspect_ui` (and read `.iauto/latest_screen.jpg` if multimodal vision is available).
   - Or via terminal CLI: run `.\iauto.cmd inspect` (add `--ocr` if WebView/canvas text is missing from the native tree).
2. **Test Single Steps Interactively**:
   - Via MCP tool: call `iauto_eval` with a one-liner like `openApp("tiktok")` or `clickId("profile_tab")`.
   - Or via terminal CLI: run `.\iauto.cmd eval "click('Profile')"` followed by `.\iauto.cmd inspect` to verify the page transition.
3. **Write Clean, Concise Scripts in `scripts/`**:
   - Read `types/iauto.d.ts` and `docs/API_CHEATSHEET.md` for exact function signatures.
   - Do **NOT** write verbose WDA/Appium/Auto.js/KuaiJS boilerplate. There is **ZERO manual memory release** (`releaseNode` / `image.release` do NOT exist and are unnecessary).
4. **Verify & Deploy**:
   - Run on device and check logs: MCP `iauto_run_script` or CLI `.\iauto.cmd run scripts/<name>.js --clear-logs --wait 15`.
   - Once verified, save to the phone's offline library: MCP `iauto_deploy_script` or CLI `.\iauto.cmd deploy scripts/<name>.js`.

---

## 2. Mandatory Coding Rules (iPhone 6s Plus / iPhone 7 & TikTok Anti-Detection)

1. **Resolution Independence**:
   - Target devices include **iPhone 7 (`375x667 pt`)**, **iPhone 6s Plus (`414x736 pt`)**, and **iPhone 16 Pro Max (`440x956 pt`)**.
   - Prefer native node selectors (`clickId`, `clickExact`, `click`, `clickRightOf`, `clickBelow`) over hardcoded coordinates. When using coordinates, scale with `device.width` and `device.height`.
2. **2GB RAM & A9/A10 Performance**:
   - On English TikTok tasks, always call `setOcrLang(["en-US"])` at the top of the script.
   - Prefer native node tree checks (`exists`, `wait`, `click`) first (~70ms); use `smartClick` or `ocrClick` only when native nodes are absent.
3. **TikTok Anti-Ban / Anti-Shadowban Best Practices**:
   - Always check exit proxy country before launching TikTok on production accounts: `ensureCountry("US")` (or target region).
   - Enable popup guard once at script start: `tiktok.autoGuard()`.
   - Never use fixed sleep intervals or fixed coordinates in loops: use `sleepRandom(minMs, maxMs)`, `tiktok.watch(minSec, maxSec)`, `chance(0.15)`, `tiktok.next()`, and `spintax("{Nice|Great} {video|post}! {🔥|❤️}")`.

---

## 3. Core Concise English API Quick Reference

- **Clicks**: `click(target, timeoutMs?)`, `clickExact(text)`, `clickId(id)`, `clickAt(target, index)`, `clickIf(target)`, `clickAny([...])`, `smartClick(text)`, `longClick(target, ms?)`, `doubleTap()`
- **Spatial Relative**: `clickRightOf(anchor, filter?)`, `clickLeftOf(...)`, `clickBelow(...)`, `clickAbove(...)`, `readBelow(anchor)`, `readRightOf(anchor)`
- **Waits & Reads**: `wait(target, ms?)`, `waitId(id, ms?)`, `waitAny([...], ms?)`, `waitGone(target, ms?)`, `exists(target)`, `findAllTexts(selector?)`, `readText(target)`
- **Swipes & Input**: `nextVideo()`, `prevVideo()`, `swipeUp()`, `swipeDown()`, `swipeLeft()`, `swipeRight()`, `back()`, `scrollClick(target, maxSwipes?)`, `input(target, text)`, `paste(target, text)`, `clearInput(target?)`
- **Apps & System**: `openApp("tiktok" | "shadowrocket" | "settings" | bundleId)`, `killApp(...)`, `restartApp(...)`, `openLink(url)`, `home()`, `saveToAlbum(urlOrDataPath)`, `totp(secret)`, `totpFresh(secret)`
- **Network Guard**: `checkIP()` -> `{ ok, ip, country, city, isp }`, `ensureCountry("US")`
- **Files & Queues (`fs`)**: `fs.popLine("accounts.txt")`, `fs.readLines(p)`, `fs.appendLine(p, s)`, `fs.addUnique("visited.txt", id)`, `fs.appendCSV("report.csv", [...])`, `fs.readJSON(p)`, `fs.writeJSON(p, obj)`
- **Architecture**: `require("./helper.js")`, `retry(3, 1000, fn)`, `defineConfig({...})`, `runFlow([{ name, when, action }], { stuckTimeoutMs: 45000, onStuck })`, `status(msg)`, `abort(reason)`
