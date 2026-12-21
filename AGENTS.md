# AGENTS.md — iAutoJS v0.9.9 AI Automation Coding Protocol (Codex / DeepSeek / Claude / Universal Agents)

You are writing and testing **iOS JavaScript automation projects** on the **iAutoJS v0.9.9** self-hosted native framework (jailbreak-free, TrollStore-free, single ~3.55MB IPA, auto self-activation on relaunch, `iautojs://` Shortcuts wakeup, double-press volume emergency stop, Dynamic UI 2.0 tabs/presets, commercial license guard, & `:9100/admin` visual cloud matrix + central account pools, supporting iPhone 6s Plus / iPhone 7 on iOS 15.x up to iPhone 16 Pro Max on iOS 27+).

## 1. Golden Workflow: Inspect First, Never Guess UI Selectors!

Whenever the user asks you to write, modify, or debug an automation script for TikTok or any iOS app:
1. **Inspect Live Screen & Native Nodes First**:
   - Via MCP tool: call `iauto_inspect_ui` (and read `.iauto/latest_screen.jpg` if multimodal vision is available).
   - Or via terminal CLI: run `.\iauto.cmd inspect` (add `--ocr` if WebView/canvas text is missing from the native tree).
   - For pure icon buttons without accessibility nodes, crop a template via MCP `iauto_crop_template` or CLI `.\iauto.cmd template crop <name.png> <x> <y> <w> <h>`, and verify with `iauto_find_image` / `.\iauto.cmd template test <name.png>`.
2. **Test Single Steps Interactively**:
   - Via MCP tool: call `iauto_eval` with a one-liner like `openApp("tiktok")`, `clickId("profile_tab")`, or `clickImage("like.png")`.
   - Or via terminal CLI: run `.\iauto.cmd eval "click('Profile')"` followed by `.\iauto.cmd inspect` to verify the page transition.
3. **Multi-File Modular Projects & Encrypted Packaging**:
   - Load or initialize a project folder: `.\iauto.cmd project init <folder> --code 1001` (auto-creates `project.json`, `src/main.js`, `images/`, `ui/ui.json`, `jsconfig.json`).
   - Read `types/iauto.d.ts` and `docs/API_MANUAL.html` for exact function signatures. Read user UI parameters via `const cfg = ui.getConfig();`.
   - Do **NOT** write verbose WDA/Appium/Auto.js/KuaiJS boilerplate. There is **ZERO manual memory release**.
4. **Verify & Pack for Server Download**:
   - Send entire project over LAN/USB to phone to run: `.\iauto.cmd project run <folder> --clear-logs --wait 15`.
   - Pack encrypted folder `build/<code_id>/` (contains `bundle.iaenc` + `ui.json` + `images/`, source protected & non-editable on phone): `.\iauto.cmd project pack <folder>`.

---

## 2. Mandatory Coding Rules (iPhone 6s Plus / iPhone 7 & TikTok Anti-Detection)

1. **Resolution Independence**:
   - Target devices include **iPhone 7 (`375x667 pt`, `@2x`)**, **iPhone 6s Plus (`414x736 pt`, `@3x`)**, and **iPhone 16 Pro Max (`440x956 pt`, `@3x`)**.
   - Prefer native node selectors (`clickId`, `clickExact`, `click`, `clickRightOf`, `clickBelow`) first, then `Accelerate` multi-scale template matching (`clickImage`, `findImage`), over hardcoded coordinates. When using coordinates, scale with `device.width` and `device.height`.
2. **2GB RAM, Anti-Background-Kill & A9/A10 Performance**:
   - On long-running iPhone 7 tasks, enable dual anti-kill protection (`keepAlive({ audio: true, location: true })`) and optional thermal protection (`setPowerSave(true)`).
   - On English TikTok tasks, call `setOcrLang(["en-US"])` and `setOcrMode("fast")` at the top of the script.
   - Wrap multi-condition page checks in `withSnapshot(() => { ... })` so multiple `exists()` / `findImage()` / `matchColor()` calls share a single IPC snapshot.
   - If the script imports media via `saveToAlbum(...)`, periodically call `cleanAlbum(2)` so 16GB/32GB iPhones never run out of storage.
3. **TikTok Anti-Ban / Anti-Shadowban Best Practices**:
   - Always check exit proxy country before launching TikTok on production accounts: `ensureCountry("US")` (or target region).
   - Enable popup guard once at script start: `tiktok.autoGuard()`.
   - Never use fixed sleep intervals or fixed coordinates in loops: use `sleepRandom(minMs, maxMs)`, `tiktok.watch(minSec, maxSec)`, `chance(0.15)`, `tiktok.next()`, and `spintax("{Nice|Great} {video|post}! {🔥|❤️}")`.

---

## 3. Core Concise English API Quick Reference

- **Snapshot, Anti-Freeze & Device**: `withSnapshot(() => ...)`, `waitPageChange(30000)`, `capturePageFingerprint()`, `hasPageChangedSince(fp)`, `getDeviceModel()`, `device.freeDiskMB()`, `keepAlive({ audio: true, location: true })`, `setPowerSave(true)`, `setBrightness(0~1)`, `muteDevice()`, `device.health()`, `gc()`
- **Clicks & Anti-Risk Biometrics**: `humanTap(target, opts?)`, `clickRandom(target, ms?, pad?)`, `clickImageRandom("icon.png", ms?, opts?)`, `click(target, timeoutMs?)`, `clickExact(text)`, `clickId(id)`, `clickAt(target, index)`, `clickIf(target)`, `clickAny([...])`, `smartClick(text)`, `longClick(target, ms?)`, `doubleTap()`
- **Spatial Relative**: `clickRightOf(anchor, filter?)`, `clickLeftOf(...)`, `clickBelow(...)`, `clickAbove(...)`, `readBelow(anchor)`, `readRightOf(anchor)`
- **Template Matching, Slider Captcha, QR & Vision**: `clickImage("icon.png", ms?, opts?)`, `findImage("icon.png", opts?)`, `findAllImages(...)`, `waitImage(...)`, `solveSlider(sliderTarget, puzzleRegion?, opts?)`, `findSliderGap(region?)`, `scanQRCode(region?)`, `generateQRCode(text, opts?)`, `screenshot(path?, region?)`, `setOcrMode("fast" | "accurate")`, `ocrAll({ region, color: "#FFFFFF" })`, `ocrClick(...)`
- **Waits, Delays & Timers**: `sleep(ms)`, `delay(ms)`, `sleepSec(sec)`, `sleepRandom(min, max)`, `timer()`, `waitUntil("HH:mm")`, `wait(target, ms?)`, `waitId(id, ms?)`, `waitAny([...], ms?)`, `waitGone(target, ms?)`, `exists(target)`, `findAllTexts(selector?)`, `readText(target)`
- **Bezier Swipes, Sliders & Human Typing**: `humanSwipe(x1, y1, x2, y2, opts?)`, `swipePath([[x,y,pauseMs?],...], ms?)`, `dragSlider(x, y, dist, ms?)`, `nextVideo()`, `prevVideo()`, `swipeUp()`, `swipeDown()`, `swipeLeft()`, `swipeRight()`, `back()`, `scrollClick(target, maxSwipes?)`, `humanType(target, text, opts?)`, `input(target, text)`, `paste(target, text)`, `clearInput(target?)`
- **Apps, VPN, Toast & Album**: `startApp("tiktok")`, `stopApp("tiktok")`, `restartApp(...)`, `clearRecentApps(maxCount?)`, `currentApp()`, `isVpnActive()`, `vpnOn({ returnApp })`, `vpnOff()`, `resetCellularIP(6)`, `toast(msg, opts?)`, `saveImageToAlbum(src)`, `saveVideoToAlbum(src)`, `clearAllPhotos()`, `cleanAlbum(keepLastN?)`, `modifyFileMD5(path)`, `totpFresh(secret)`
- **Storage DB, UI 2.0, Multi-Threading, Cloud Pools & Webhooks**: `storage.open("ns")`, `storage.get(k, def?)`, `storage.set(k, v)`, `storage.incr(k, 1)`, `ui.getConfig()`, `ui.getLicense()`, `threads.start(fn)`, `threads.setShared(k, v)`, `threads.getShared(k, def?)`, `threads.stopAll()`, `cloud.popTask("pool")`, `cloud.pushResult("leads", {...})`, `notify.bark(key, title, body)`, `notify.feishu(url, title, text)`, `console.log/warn/error`, `setTimeout/setInterval`, `http.download(url, savePath)`, `crypto.md5(str)`, `crypto.sha256(str)`, `checkIP()`, `ensureCountry("US")`, `fs.popLine("accounts.txt")`, `requestHuman("captcha")`, `reportCloud(event, data)`, `runFlow([...], opts)`
