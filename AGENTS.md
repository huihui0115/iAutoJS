# AGENTS.md — iAutoJS v0.4.0 AI Automation Coding Protocol (Codex / DeepSeek / Claude / Universal Agents)

You are writing and testing **iOS JavaScript automation scripts** on the **iAutoJS v0.4.0** self-hosted native framework (jailbreak-free, TrollStore-free, single ~3.2MB IPA, supporting iPhone 6s Plus / iPhone 7 on iOS 15.x up to iPhone 16 Pro Max on iOS 27+).

## 1. Golden Workflow: Inspect First, Never Guess UI Selectors!

Whenever the user asks you to write, modify, or debug an automation script for TikTok or any iOS app:
1. **Inspect Live Screen & Native Nodes First**:
   - Via MCP tool: call `iauto_inspect_ui` (and read `.iauto/latest_screen.jpg` if multimodal vision is available).
   - Or via terminal CLI: run `.\iauto.cmd inspect` (add `--ocr` if WebView/canvas text is missing from the native tree).
   - For pure icon buttons without accessibility nodes, crop a template via MCP `iauto_crop_template` or CLI `.\iauto.cmd template crop <name.png> <x> <y> <w> <h>`, and verify with `iauto_find_image` / `.\iauto.cmd template test <name.png>`.
2. **Test Single Steps Interactively**:
   - Via MCP tool: call `iauto_eval` with a one-liner like `openApp("tiktok")`, `clickId("profile_tab")`, or `clickImage("like.png")`.
   - Or via terminal CLI: run `.\iauto.cmd eval "click('Profile')"` followed by `.\iauto.cmd inspect` to verify the page transition.
3. **Write Clean, Concise Scripts in `scripts/`**:
   - Read `types/iauto.d.ts` and `docs/API_CHEATSHEET.md` for exact function signatures.
   - Do **NOT** write verbose WDA/Appium/Auto.js/KuaiJS boilerplate. There is **ZERO manual memory release** (`releaseNode` / `image.release` do NOT exist and are unnecessary).
4. **Verify & Deploy**:
   - Run on device and check logs: MCP `iauto_run_script` or CLI `.\iauto.cmd run scripts/<name>.js --clear-logs --wait 15` (automatically syncs local `require()` modules and PNG templates).
   - Once verified, save to the phone's offline library: MCP `iauto_deploy_script` or CLI `.\iauto.cmd deploy scripts/<name>.js`.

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

- **Snapshot & Tuning**: `withSnapshot(() => ...)`, `setTreeOptions({ maxDepth, maxChildren })`, `keepAlive({ audio: true, location: true })`, `setPowerSave(true)`, `device.health()`, `gc()`
- **Clicks**: `click(target, timeoutMs?)`, `clickExact(text)`, `clickId(id)`, `clickAt(target, index)`, `clickIf(target)`, `clickAny([...])`, `smartClick(text)`, `longClick(target, ms?)`, `doubleTap()`
- **Spatial Relative**: `clickRightOf(anchor, filter?)`, `clickLeftOf(...)`, `clickBelow(...)`, `clickAbove(...)`, `readBelow(anchor)`, `readRightOf(anchor)`
- **Template Matching & Vision**: `clickImage("icon.png", ms?, opts?)`, `findImage("icon.png", opts?)`, `findAllImages(...)`, `waitImage(...)`, `screenshot(path?, region?)`, `setOcrMode("fast" | "accurate")`, `ocrAll({ region, color: "#FFFFFF" })`, `ocrClick(...)`
- **Waits & Reads**: `wait(target, ms?)`, `waitId(id, ms?)`, `waitAny([...], ms?)`, `waitGone(target, ms?)`, `exists(target)`, `findAllTexts(selector?)`, `readText(target)`
- **Swipes & Input**: `nextVideo()`, `prevVideo()`, `swipeUp()`, `swipeDown()`, `swipeLeft()`, `swipeRight()`, `back()`, `scrollClick(target, maxSwipes?)`, `input(target, text)`, `paste(target, text)`, `clearInput(target?)`
- **Apps, Album & TikTok**: `openApp("tiktok" | "shadowrocket" | "settings" | bundleId)`, `killApp(...)`, `restartApp(...)`, `openLink(url)`, `tiktok.jumpProfile(user)`, `tiktok.jumpVideo(id)`, `tiktok.jumpTag(tag)`, `saveToAlbum(src)`, `cleanAlbum(keepLastN?)`, `totpFresh(secret)`
- **Network, Files & Cloud**: `checkIP()`, `ensureCountry("US")`, `fs.popLine("accounts.txt")`, `fs.addUnique("visited.txt", id)`, `fs.appendCSV("report.csv", [...])`, `defineConfig({...})`, `requestHuman("captcha")`, `reportCloud(event, data)`, `runFlow([...], opts)`
