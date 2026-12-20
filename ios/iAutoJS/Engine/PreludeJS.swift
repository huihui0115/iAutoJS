//
//  PreludeJS.swift
//  iAutoJS v0.5.0 生产级全量纯英文极简标准库
//  （0ms 自动注入，免手动内存释放，覆盖加密多文件工程 require/ui.getConfig、真原生多线程 threads.*、VPN 开关与毫秒探测、30s 页面防卡死指纹、防风控范围随机点击、跨 App 手机弹窗 Toast 及 TikTok 全套工具）
//

import Foundation

enum PreludeJS {
    static let source: String = #"""
(function (global) {
  "use strict";

  // 立即将内存模块读取钩子捕获入私有闭包并从全局对象抹除，防止业务脚本或动态参数越权读取加密包源码
  const __privateReadModuleScript = (typeof global.__readModuleScript === "function") ? global.__readModuleScript : null;
  try {
    delete global.__readModuleScript;
  } catch (_) {
    global.__readModuleScript = undefined;
  }

  // =========================================================================
  // 0. Standard `console.*` + Single-Thread Interruptible Timer & Async Promise Loop
  // =========================================================================
  function __formatConsoleArgs(args) {
    const parts = [];
    for (let i = 0; i < args.length; i++) {
      const v = args[i];
      if (v === null) parts.push("null");
      else if (v === undefined) parts.push("undefined");
      else if (v instanceof Error) parts.push(v.stack ? `${v.message}\n${v.stack}` : String(v));
      else if (typeof v === "object") {
        try { parts.push(JSON.stringify(v)); } catch (_) { parts.push(String(v)); }
      } else {
        parts.push(String(v));
      }
    }
    return parts.join(" ");
  }

  const __consoleTimers = Object.create(null);
  const console = {
    log: function () {
      const msg = __formatConsoleArgs(arguments);
      if (typeof __logLevel === "function") __logLevel("JS", msg);
      else log(msg);
    },
    info: function () {
      const msg = __formatConsoleArgs(arguments);
      if (typeof __logLevel === "function") __logLevel("INFO", msg);
      else log("[INFO]", msg);
    },
    debug: function () {
      const msg = __formatConsoleArgs(arguments);
      if (typeof __logLevel === "function") __logLevel("JS", "[DEBUG] " + msg);
      else log("[DEBUG]", msg);
    },
    warn: function () {
      const msg = __formatConsoleArgs(arguments);
      if (typeof __logLevel === "function") __logLevel("WARN", msg);
      else log("[WARN]", msg);
    },
    error: function () {
      const msg = __formatConsoleArgs(arguments);
      if (typeof __logLevel === "function") __logLevel("ERROR", msg);
      else log("[ERROR]", msg);
    },
    time: function (label) {
      __consoleTimers[String(label || "default")] = Date.now();
    },
    timeEnd: function (label) {
      const k = String(label || "default");
      const t0 = __consoleTimers[k];
      if (t0 !== undefined) {
        delete __consoleTimers[k];
        console.info(`${k}: ${Date.now() - t0}ms`);
      }
    }
  };

  let __nextTimerId = 1;
  const __timerQueue = [];

  function setTimeout(callback, delayMs) {
    if (typeof callback !== "function") {
      throw new TypeError("setTimeout expects a function callback");
    }
    const id = __nextTimerId++;
    const rawWait = Number(delayMs);
    const waitMs = Number.isFinite(rawWait) ? Math.max(0, rawWait) : 0;
    const extraArgs = Array.prototype.slice.call(arguments, 2);
    __timerQueue.push({
      id: id,
      dueAt: Date.now() + waitMs,
      intervalMs: waitMs,
      repeat: false,
      fn: callback,
      args: extraArgs
    });
    return id;
  }

  function setInterval(callback, intervalMs) {
    if (typeof callback !== "function") {
      throw new TypeError("setInterval expects a function callback");
    }
    const id = __nextTimerId++;
    const rawGap = Number(intervalMs);
    const gap = Number.isFinite(rawGap) ? Math.max(10, rawGap) : 10;
    const extraArgs = Array.prototype.slice.call(arguments, 2);
    __timerQueue.push({
      id: id,
      dueAt: Date.now() + gap,
      intervalMs: gap,
      repeat: true,
      fn: callback,
      args: extraArgs
    });
    return id;
  }

  function clearTimeout(timerId) {
    const id = Number(timerId);
    for (let i = __timerQueue.length - 1; i >= 0; i--) {
      if (__timerQueue[i].id === id) {
        __timerQueue.splice(i, 1);
      }
    }
  }
  const clearInterval = clearTimeout;

  let __pendingTopPromises = 0;
  let __topPromiseHasRejection = false;
  let __topPromiseRejectedErr = null;

  function __trackTopPromise(topResult) {
    if (topResult && (typeof topResult === "object" || typeof topResult === "function") && typeof topResult.then === "function") {
      __pendingTopPromises++;
      topResult.then(
        function () { __pendingTopPromises = Math.max(0, __pendingTopPromises - 1); },
        function (err) {
          __pendingTopPromises = Math.max(0, __pendingTopPromises - 1);
          __topPromiseHasRejection = true;
          __topPromiseRejectedErr = err;
        }
      );
    }
  }

  /**
   * 单步推进事件循环并立即将栈帧交还宿主，使 JavaScriptCore 自动排空所有 async/await Promise 微任务链：
   * 返回值: -1 = 队列与顶层 Promise 已全部完成；>= 0 = 距离下一最近定时器的等待毫秒数
   */
  function __stepEventLoop() {
    if (__topPromiseHasRejection) {
      const err = __topPromiseRejectedErr;
      __topPromiseHasRejection = false;
      __topPromiseRejectedErr = null;
      __timerQueue.length = 0;
      throw err;
    }
    if (isStopped()) {
      __timerQueue.length = 0;
      return -1;
    }
    if (__timerQueue.length === 0) {
      return __pendingTopPromises > 0 ? 15 : -1;
    }

    __timerQueue.sort(function (a, b) { return a.dueAt - b.dueAt; });
    const now = Date.now();
    if (__timerQueue[0].dueAt > now) {
      return Math.min(60, Math.max(1, __timerQueue[0].dueAt - now));
    }

    // 触发当前已到期的所有定时器，单个回调异常隔离不拖垮整轮循环；超 64 个时让出 2ms 防忙等
    let guardCount = 0;
    while (!isStopped() && __timerQueue.length > 0 && __timerQueue[0].dueAt <= Date.now() && guardCount < 64) {
      guardCount++;
      const task = __timerQueue.shift();
      if (task.repeat) {
        task.dueAt = Date.now() + task.intervalMs;
        __timerQueue.push(task);
      }
      try {
        task.fn.apply(global, task.args);
      } catch (timerErr) {
        if (String(timerErr || "").indexOf("__IAUTOJS_CANCELLED__") >= 0) {
          throw timerErr;
        }
        const tmsg = (timerErr && timerErr.message) ? timerErr.message : String(timerErr);
        if (typeof __logError === "function") __logError("[定时器异常] " + tmsg);
      }
      __timerQueue.sort(function (a, b) { return a.dueAt - b.dueAt; });
    }
    return guardCount >= 64 ? 2 : 0;
  }

  // =========================================================================
  // 1. Overseas & TikTok Ecosystem App Registry + Device Extensions
  // =========================================================================
  const APP_MAP = {
    tiktok: ["com.zhiliaoapp.musically", "com.ss.iphone.ugc.Trill"],
    tiktok_global: "com.zhiliaoapp.musically",
    tiktok_asia: "com.ss.iphone.ugc.Trill",
    tiktok_studio: "com.zhiliaoapp.musically.creator",
    capcut: "com.lemon.lvoverseas",
    shadowrocket: "com.liguangming.Shadowrocket",
    quantumultx: "com.crossutility.quantumult-x",
    stash: "ws.stash.app.mac",
    singbox: "io.nekohasekai.sfavt",
    v2box: "com.v2ray.v2box",
    potatso: "com.touchingapp.potatsolite",
    instagram: "com.burbn.instagram",
    youtube: "com.google.ios.youtube",
    facebook: "com.facebook.Facebook",
    whatsapp: "net.whatsapp.WhatsApp",
    telegram: "ph.telegra.Telegraph",
    twitter: "com.atebits.Tweetie2",
    x: "com.atebits.Tweetie2",
    gmail: "com.google.Gmail",
    outlook: "com.microsoft.Office.Outlook",
    discord: "com.hammerandchisel.discord",
    reddit: "com.reddit.Reddit",
    safari: "com.apple.mobilesafari",
    appstore: "com.apple.AppStore",
    settings: "com.apple.Preferences",
    photos: "com.apple.mobileslideshow",
    camera: "com.apple.camera",
    files: "com.apple.DocumentsApp",
    notes: "com.apple.mobilenotes"
  };

  function resolveBundles(nameOrId) {
    if (!nameOrId) return [];
    const key = String(nameOrId).trim().toLowerCase().replace(/[\s_-]+/g, "");
    for (const k in APP_MAP) {
      if (k.replace(/_/g, "") === key) {
        const v = APP_MAP[k];
        return Array.isArray(v) ? v : [v];
      }
    }
    return [String(nameOrId).trim()];
  }

  // Attach dynamic health, model, disk, brightness & power-save methods onto global `device`
  function deviceHealth() {
    return (typeof __deviceHealth === "function") ? __deviceHealth() : {};
  }
  function freeDiskMB() {
    return (typeof __freeDiskMB === "function") ? __freeDiskMB() : 0;
  }
  function getDeviceModel() {
    if (global.device && global.device.modelName) return String(global.device.modelName);
    const h = deviceHealth();
    return String(h.modelName || (global.device && global.device.machine) || "iPhone");
  }
  function setPowerSave(enabled) {
    return (typeof __setPowerSave === "function") ? __setPowerSave(Boolean(enabled)) : false;
  }
  function setBrightness(value) {
    const v = Math.min(1.0, Math.max(0.0, Number(value ?? 0.5)));
    return (typeof __setBrightness === "function") ? __setBrightness(v) : false;
  }
  function getBrightness() {
    return (typeof __getBrightness === "function") ? __getBrightness() : 0.5;
  }
  function keepScreenOn(enabled) {
    return (typeof __keepScreenOn === "function") ? __keepScreenOn(enabled === undefined ? true : Boolean(enabled)) : false;
  }
  function muteDevice() {
    // 先打开音量急停静默窗口，防止连按音量减误触发“双击音量键急停”导致脚本自停
    if (typeof __suppressVolumeEmergencyStop === "function") {
      __suppressVolumeEmergencyStop(3.0);
    }
    try {
      for (let i = 0; i < 16 && !isStopped(); i++) {
        gesture.pressKey("volumeDown");
        sleep(45);
      }
    } finally {
      if (typeof __suppressVolumeEmergencyStop === "function") {
        __suppressVolumeEmergencyStop(1.2);
      }
    }
    return true;
  }
  function gc() {
    return (typeof __forceGC === "function") ? __forceGC() : {};
  }
  function keepAlive(opts) {
    return (typeof __setKeepAlive === "function") ? __setKeepAlive(opts === undefined ? true : opts) : { ok: false };
  }
  if (global.device && typeof global.device === "object") {
    global.device.health = deviceHealth;
    global.device.freeDiskMB = freeDiskMB;
    global.device.getModel = getDeviceModel;
    global.device.setPowerSave = setPowerSave;
    global.device.setBrightness = setBrightness;
    global.device.getBrightness = getBrightness;
    global.device.keepScreenOn = keepScreenOn;
    global.device.mute = muteDevice;
    global.device.gc = gc;
  }

  // =========================================================================
  // 2. Delays, Timers, Toast Banner, Native Dialogs & Anti-Detection Randomizers
  // =========================================================================
  function randInt(min, max) {
    const a = Math.ceil(Math.min(min, max));
    const b = Math.floor(Math.max(min, max));
    return Math.floor(Math.random() * (b - a + 1)) + a;
  }

  function randFloat(min, max) {
    return min + Math.random() * (max - min);
  }

  function chance(probability) {
    return Math.random() < Number(probability || 0);
  }

  function delay(ms) {
    sleep(Math.max(0, Math.round(Number(ms || 0))));
  }

  function sleepSec(seconds) {
    sleep(Math.max(0, Math.round(Number(seconds || 0) * 1000)));
  }

  function sleepRandom(minMs, maxMs) {
    const hi = (maxMs === undefined) ? Math.round(minMs * 1.35) : maxMs;
    sleep(randInt(minMs, hi));
  }

  function timer() {
    let startTs = Date.now();
    return {
      elapsedMs: function () { return Date.now() - startTs; },
      elapsedSec: function () { return Math.floor((Date.now() - startTs) / 1000); },
      reset: function () { startTs = Date.now(); }
    };
  }

  function waitUntil(timeStr) {
    const clean = String(timeStr || "").trim();
    const match = /^(\d{1,2}):(\d{1,2})(?::(\d{1,2}))?$/.exec(clean);
    if (!match) return false;
    const rawH = parseInt(match[1], 10);
    const rawM = parseInt(match[2], 10);
    const rawS = match[3] !== undefined ? parseInt(match[3], 10) : 0;
    if (isNaN(rawH) || isNaN(rawM) || isNaN(rawS) || rawH < 0 || rawH > 23 || rawM < 0 || rawM > 59 || rawS < 0 || rawS > 59) {
      return false;
    }
    const hh = rawH, mm = rawM, ss = rawS;

    const now = new Date();
    const target = new Date(now.getFullYear(), now.getMonth(), now.getDate(), hh, mm, ss, 0);
    if (target.getTime() <= now.getTime()) {
      target.setDate(target.getDate() + 1);
    }
    log(`[waitUntil] Waiting until ${timeStr} (${Math.round((target.getTime() - now.getTime()) / 1000)}s)...`);
    let tick = 0;
    while (!isStopped() && Date.now() < target.getTime()) {
      if (tick++ % 15 === 0) {
        pip.setStatus("Wait " + timeStr);
      }
      const remain = target.getTime() - Date.now();
      sleep(Math.min(1000, Math.max(50, remain)));
    }
    return !isStopped();
  }

  function randomChoice(arr) {
    if (!Array.isArray(arr) || arr.length === 0) return undefined;
    return arr[randInt(0, arr.length - 1)];
  }

  function randomString(len, charset) {
    const chars = charset || "abcdefghijklmnopqrstuvwxyz0123456789";
    let out = "";
    const n = Math.max(1, Number(len || 8));
    for (let i = 0; i < n; i++) {
      out += chars.charAt(randInt(0, chars.length - 1));
    }
    return out;
  }

  /**
   * Expand nested spintax template without stateful regex lastIndex bugs:
   * e.g. spintax("{Awesome|Great} {video|clip}! {🔥|❤️}")
   */
  function spintax(template) {
    let str = String(template ?? "");
    let guard = 0;
    while (guard++ < 15) {
      const next = str.replace(/\{([^{}]+)\}/g, function (_, group) {
        const parts = group.split("|");
        return parts[randInt(0, parts.length - 1)];
      });
      if (next === str) break;
      str = next;
    }
    return str;
  }

  function status(text) {
    const msg = String(text ?? "");
    pip.setStatus(msg);
    log("[Status]", msg);
  }

  /**
   * Android-like Toast on iOS:
   * - Inside iAutoJS foreground: floating dark capsule at bottom
   * - Cross-app background (e.g. inside TikTok): native iOS top capsule notification banner + PiP overlay
   */
  function toast(message, options) {
    const msg = String(message ?? "");
    if (!msg) return false;
    let banner = true;
    let durationMs = 2500;
    if (typeof options === "number") {
      durationMs = Math.max(800, options);
    } else if (options && typeof options === "object") {
      if (options.banner !== undefined) banner = Boolean(options.banner);
      if (options.duration !== undefined) durationMs = Math.max(800, Number(options.duration));
      if (options.durationMs !== undefined) durationMs = Math.max(800, Number(options.durationMs));
    }
    log("[Toast]", msg);
    if (typeof __showToast === "function") {
      return __showToast(msg, banner, durationMs);
    }
    pip.setStatus(msg);
    return true;
  }

  function alert(titleOrMsg, maybeMsg) {
    const title = (maybeMsg === undefined) ? "提示" : String(titleOrMsg ?? "提示");
    const msg = (maybeMsg === undefined) ? String(titleOrMsg ?? "") : String(maybeMsg ?? "");
    if (typeof __showDialog === "function") {
      __showDialog("alert", title, msg, "");
      return true;
    }
    toast(title + ": " + msg);
    return true;
  }

  function confirm(titleOrMsg, maybeMsg) {
    const title = (maybeMsg === undefined) ? "请确认" : String(titleOrMsg ?? "请确认");
    const msg = (maybeMsg === undefined) ? String(titleOrMsg ?? "") : String(maybeMsg ?? "");
    if (typeof __showDialog === "function") {
      const res = __showDialog("confirm", title, msg, "");
      return Boolean(res && res.confirmed);
    }
    return false;
  }

  function prompt(title, defaultText, message) {
    const t = String(title ?? "请输入");
    const def = (defaultText === undefined) ? "" : String(defaultText);
    const msg = (message === undefined) ? "" : String(message);
    if (typeof __showDialog === "function") {
      const res = __showDialog("prompt", t, msg, def);
      return (res && res.confirmed) ? String(res.text ?? "") : null;
    }
    return null;
  }

  function abort(reason) {
    const msg = String(reason || "Aborted");
    pip.setStatus("ABORT: " + msg);
    log("[ABORT]", msg);
    if (typeof sys !== "undefined") sys.vibrate();
    throw new Error("[Abort] " + msg);
  }

  function tapRectHuman(bounds, maxJitterPt) {
    if (!bounds) return false;
    const safeRx = Math.min(maxJitterPt ?? 6, Math.max(1, (bounds.width || 4) * 0.22));
    const safeRy = Math.min(maxJitterPt ?? 6, Math.max(1, (bounds.height || 4) * 0.22));
    const x = bounds.centerX + randFloat(-safeRx, safeRx);
    const y = bounds.centerY + randFloat(-safeRy, safeRy);
    return gesture.tap(x, y, randInt(36, 76));
  }

  /**
   * Anti-Risk Full-Bounds Random Click:
   * Intersects `bounds` with visible screen first, then uniformly picks a safe random point across the inner area.
   */
  function tapRectRandomRange(bounds, paddingRatio) {
    if (!bounds) return false;
    const w = Number(bounds.width || 0);
    const h = Number(bounds.height || 0);
    const bx = (bounds.x !== undefined) ? Number(bounds.x) : (Number(bounds.centerX || 0) - w * 0.5);
    const by = (bounds.y !== undefined) ? Number(bounds.y) : (Number(bounds.centerY || 0) - h * 0.5);
    const visX0 = Math.max(2, bx);
    const visY0 = Math.max(2, by);
    const visX1 = Math.min(device.width - 2, bx + w);
    const visY1 = Math.min(device.height - 2, by + h);
    const vw = visX1 - visX0;
    const vh = visY1 - visY0;
    if (vw <= 2 || vh <= 2) {
      const cx = Math.max(2, Math.min(device.width - 2, bx + w * 0.5));
      const cy = Math.max(2, Math.min(device.height - 2, by + h * 0.5));
      return tapPointHuman(cx, cy, 1.5);
    }
    const pad = Math.min(0.45, Math.max(0.05, Number(paddingRatio === undefined ? 0.18 : paddingRatio)));
    const rx = visX0 + vw * randFloat(pad, 1.0 - pad);
    const ry = visY0 + vh * randFloat(pad, 1.0 - pad);
    return gesture.tap(rx, ry, randInt(38, 84));
  }

  function tapPointHuman(x, y, jitterPt) {
    const j = (jitterPt === undefined) ? 2.5 : Math.abs(jitterPt);
    const px = Math.max(1, Math.min(device.width - 1, Number(x) + randFloat(-j, j)));
    const py = Math.max(1, Math.min(device.height - 1, Number(y) + randFloat(-j, j)));
    return gesture.tap(px, py, randInt(36, 76));
  }

  // =========================================================================
  // 3. Snapshot Frame Locking (`withSnapshot`), Anti-Freeze Page Change Detection & Nodes
  // =========================================================================
  function withSnapshot(fn) {
    if (typeof fn !== "function") return undefined;
    if (typeof __lockSnapshot === "function") __lockSnapshot();
    try {
      return fn();
    } finally {
      if (typeof __unlockSnapshot === "function") __unlockSnapshot();
    }
  }

  function setTreeOptions(opts) {
    return (typeof __setTreeOptions === "function") ? __setTreeOptions(opts || {}) : {};
  }

  function isNodeObject(v) {
    return v && typeof v === "object" && typeof v.click === "function" && v.bounds !== undefined;
  }

  function isSelectorObject(v) {
    return v && typeof v === "object" && typeof v.findOne === "function";
  }

  function nodeMatchesKeyword(n, kw) {
    if (!n || !kw) return false;
    return n.id === kw
      || (n.text && n.text.indexOf(kw) !== -1)
      || (n.label && n.label.indexOf(kw) !== -1)
      || (n.title && n.title.indexOf(kw) !== -1)
      || (n.value && n.value.indexOf(kw) !== -1);
  }

  function buildSelector(target, exact) {
    if (isSelectorObject(target)) return target;
    // 支持极简多参数对象选择器: e.g. click({ type: "Button", textContains: "Follow", enabled: true, index: 0 })
    if (target && typeof target === "object" && !isNodeObject(target)) {
      let sel = node().maxDepth(target.maxDepth !== undefined ? Number(target.maxDepth) : 28);
      if (target.includeOffscreen) sel = sel.includeOffscreen();
      if (target.visible !== undefined) sel = sel.visible(Boolean(target.visible));
      if (target.enabled !== undefined) sel = sel.enabled(Boolean(target.enabled));
      if (target.selected !== undefined) sel = sel.selected(Boolean(target.selected));
      if (target.type) sel = sel.type(String(target.type));
      if (target.id !== undefined && target.id !== "") sel = sel.id(String(target.id));
      if (target.idContains) sel = sel.idContains(String(target.idContains));
      if (target.text !== undefined) sel = sel.text(String(target.text));
      if (target.textContains) sel = sel.textContains(String(target.textContains));
      if (target.textMatches) sel = sel.textMatches(String(target.textMatches));
      if (target.label !== undefined) sel = sel.label(String(target.label));
      if (target.labelContains) sel = sel.labelContains(String(target.labelContains));
      if (target.title !== undefined) sel = sel.title(String(target.title));
      if (target.titleContains) sel = sel.titleContains(String(target.titleContains));
      if (target.value !== undefined) sel = sel.value(String(target.value));
      if (target.valueContains) sel = sel.valueContains(String(target.valueContains));
      if (target.depth !== undefined) sel = sel.depth(Number(target.depth));
      if (target.process) sel = sel.process(String(target.process));
      const reg = target.region || target.boundsInside;
      if (Array.isArray(reg) && reg.length >= 4) {
        sel = sel.boundsInside(Number(reg[0]), Number(reg[1]), Number(reg[2]), Number(reg[3]));
      }
      if (target.index !== undefined) sel = sel.index(Number(target.index));
      return sel;
    }
    const str = String(target ?? "");
    const sel = node().maxDepth(24);
    return exact ? sel.text(str) : sel.textContains(str);
  }

  function wait(target, timeoutMs) {
    if (isNodeObject(target)) return target;
    const ms = (timeoutMs === undefined) ? 5000 : Math.max(0, Number(timeoutMs));
    return buildSelector(target, false).findOne(ms);
  }

  function waitExact(text, timeoutMs) {
    const ms = (timeoutMs === undefined) ? 5000 : Math.max(0, Number(timeoutMs));
    return buildSelector(text, true).findOne(ms);
  }

  function waitId(id, timeoutMs) {
    const ms = (timeoutMs === undefined) ? 5000 : Math.max(0, Number(timeoutMs));
    return node().maxDepth(24).id(String(id)).findOne(ms);
  }

  function waitAny(targets, timeoutMs) {
    if (!Array.isArray(targets) || targets.length === 0) return null;
    const ms = (timeoutMs === undefined) ? 8000 : Math.max(0, Number(timeoutMs));
    const deadline = Date.now() + ms;
    do {
      const all = node().maxDepth(24).findAll();
      for (let i = 0; i < targets.length; i++) {
        const kw = String(targets[i]);
        for (let j = 0; j < all.length; j++) {
          if (nodeMatchesKeyword(all[j], kw)) return kw;
        }
      }
      if (Date.now() >= deadline) break;
      sleep(200);
    } while (!isStopped() && Date.now() < deadline);
    return null;
  }

  function waitAll(targets, timeoutMs) {
    if (!Array.isArray(targets) || targets.length === 0) return true;
    const ms = (timeoutMs === undefined) ? 8000 : Math.max(0, Number(timeoutMs));
    const deadline = Date.now() + ms;
    do {
      const all = node().maxDepth(24).findAll();
      const allHit = targets.every(function (kw) {
        const s = String(kw);
        return all.some(function (n) { return nodeMatchesKeyword(n, s); });
      });
      if (allHit) return true;
      if (Date.now() >= deadline) break;
      sleep(200);
    } while (!isStopped() && Date.now() < deadline);
    return false;
  }

  function waitGone(target, timeoutMs) {
    const ms = (timeoutMs === undefined) ? 8000 : Math.max(0, Number(timeoutMs));
    return buildSelector(target, false).waitGone(ms);
  }

  function exists(target) {
    if (isNodeObject(target)) return true;
    return buildSelector(target, false).exists();
  }

  function existsId(id) {
    return node().maxDepth(24).id(String(id)).exists();
  }

  function countNodes(target) {
    return buildSelector(target, false).findAll().length;
  }

  function findAllTexts(target) {
    const list = target ? buildSelector(target, false).findAll() : node().maxDepth(22).findAll();
    const out = [];
    for (let i = 0; i < list.length; i++) {
      const t = (list[i].text || list[i].value || "").trim();
      if (t && out.indexOf(t) === -1) out.push(t);
    }
    return out;
  }

  function readText(target, timeoutMs) {
    const el = wait(target, (timeoutMs === undefined) ? 1500 : timeoutMs);
    if (!el) return "";
    if ((el.type === "TextField" || el.type === "SearchField" || el.type === "TextView") && el.value) {
      return el.value;
    }
    return el.text || el.value || "";
  }

  function click(a, b) {
    if (typeof a === "number" && typeof b === "number") {
      return tapPointHuman(a, b, 2.5);
    }
    if (isNodeObject(a)) {
      return tapRectHuman(a.bounds);
    }
    const timeoutMs = (typeof b === "number") ? b : 3000;
    const el = wait(a, timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  /**
   * Click a random point inside the target node's valid bounds (anti-risk detection).
   */
  function clickRandom(target, timeoutMs, paddingRatio) {
    if (isNodeObject(target)) {
      const pad = (typeof timeoutMs === "number" && timeoutMs > 0 && timeoutMs < 1) ? timeoutMs : paddingRatio;
      return tapRectRandomRange(target.bounds, pad);
    }
    const ms = (typeof timeoutMs === "number") ? timeoutMs : 3000;
    const el = wait(target, ms);
    return el ? tapRectRandomRange(el.bounds, paddingRatio) : false;
  }

  function clickExact(text, timeoutMs) {
    const el = waitExact(text, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  function clickId(id, timeoutMs) {
    const el = waitId(id, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  function clickAt(target, index, timeoutMs) {
    const ms = (timeoutMs === undefined) ? 3000 : Math.max(0, Number(timeoutMs));
    const deadline = Date.now() + ms;
    do {
      const list = buildSelector(target, false).findAll();
      if (list.length > 0) {
        const idx = index < 0 ? list.length + index : index;
        if (idx >= 0 && idx < list.length) {
          return tapRectHuman(list[idx].bounds);
        }
      }
      if (ms === 0 || Date.now() >= deadline) break;
      sleep(180);
    } while (!isStopped() && Date.now() < deadline);
    return false;
  }

  function clickIf(target) {
    return click(target, 0);
  }

  function clickAny(targets) {
    if (!Array.isArray(targets) || targets.length === 0) return false;
    const all = node().maxDepth(24).findAll();
    for (let i = 0; i < targets.length; i++) {
      const kw = String(targets[i]);
      for (let j = 0; j < all.length; j++) {
        if (nodeMatchesKeyword(all[j], kw)) {
          return tapRectHuman(all[j].bounds);
        }
      }
    }
    return false;
  }

  function smartClick(text, timeoutMs) {
    const total = (timeoutMs === undefined) ? 3000 : Math.max(0, Number(timeoutMs));
    const nodeWait = Math.min(1200, total);
    if (click(text, nodeWait)) return true;
    return ocrClick(String(text), Math.max(0, total - nodeWait));
  }

  function longClick(a, b, c) {
    if (typeof a === "number" && typeof b === "number") {
      return gesture.longPress(a + randFloat(-2, 2), b + randFloat(-2, 2), c || 800);
    }
    const el = isNodeObject(a) ? a : wait(a, 2500);
    if (!el) return false;
    return gesture.longPress(el.bounds.centerX, el.bounds.centerY, b || 800);
  }

  function doubleTap(x, y) {
    const tx = (typeof x === "number") ? x : device.width * randFloat(0.42, 0.68);
    const ty = (typeof y === "number") ? y : device.height * randFloat(0.38, 0.58);
    tapPointHuman(tx, ty, 3);
    sleep(randInt(65, 115));
    return tapPointHuman(tx + randFloat(-4, 4), ty + randFloat(-4, 4), 2);
  }

  function randGaussianClamped(mean, sigma, minVal, maxVal) {
    let u = 0, v = 0;
    while (u === 0) u = Math.random();
    while (v === 0) v = Math.random();
    const z = Math.sqrt(-2.0 * Math.log(u)) * Math.cos(2.0 * Math.PI * v);
    const val = mean + z * sigma;
    return Math.min(maxVal, Math.max(minVal, val));
  }

  function tapBoundsGaussian(rect, opts) {
    if (!rect) return false;
    const sw = Number(device.width) || 375;
    const sh = Number(device.height) || 667;
    const rx = Number(rect.x !== undefined ? rect.x : (Number(rect.centerX || 0) - Number(rect.width || 0) / 2));
    const ry = Number(rect.y !== undefined ? rect.y : (Number(rect.centerY || 0) - Number(rect.height || 0) / 2));
    const rw = Math.max(2, Number(rect.width || 8));
    const rh = Math.max(2, Number(rect.height || 8));

    const visLeft = Math.max(2, rx);
    const visTop = Math.max(2, ry);
    const visRight = Math.min(sw - 2, rx + rw);
    const visBottom = Math.min(sh - 2, ry + rh);
    if (visRight <= visLeft || visBottom <= visTop) return false;

    const vw = visRight - visLeft;
    const vh = visBottom - visTop;
    const padRatio = (opts && typeof opts.paddingRatio === "number") ? Math.min(0.42, Math.max(0.05, opts.paddingRatio)) : 0.16;
    const minX = visLeft + vw * padRatio;
    const maxX = visRight - vw * padRatio;
    const minY = visTop + vh * padRatio;
    const maxY = visBottom - vh * padRatio;
    const cx = (visLeft + visRight) * 0.5;
    const cy = (visTop + visBottom) * 0.5;
    const tx = (maxX > minX) ? randGaussianClamped(cx, (maxX - minX) * 0.28, minX, maxX) : cx;
    const ty = (maxY > minY) ? randGaussianClamped(cy, (maxY - minY) * 0.28, minY, maxY) : cy;
    const pressMs = (opts && typeof opts.durationMs === "number") ? Math.max(15, opts.durationMs) : randInt(38, 86);
    return gesture.tap(tx, ty, pressMs);
  }

  /**
   * 生物拟人点击：采用二维截断高斯正态分布聚焦元素中心甜点区 + 随机按压微时长 (38~86ms)。
   * 支持坐标 humanTap(x, y)、节点对象、.png 小图模板或任意节点选择器。
   */
  function humanTap(a, b, c) {
    if (typeof a === "number" && typeof b === "number") {
      const opts = (c && typeof c === "object") ? c : {};
      const r = typeof opts.jitter === "number" ? opts.jitter : 3.5;
      const tx = randGaussianClamped(a, r * 0.45, Math.max(2, a - r), Math.min(device.width - 2, a + r));
      const ty = randGaussianClamped(b, r * 0.45, Math.max(2, b - r), Math.min(device.height - 2, b + r));
      return gesture.tap(tx, ty, opts.durationMs || randInt(38, 86));
    }
    if (Array.isArray(a) && a.length >= 2) {
      return humanTap(Number(a[0]), Number(a[1]), b);
    }
    const opts = (typeof b === "object" && b !== null) ? b : ((typeof c === "object" && c !== null) ? c : {});
    const timeoutMs = (typeof b === "number") ? b : (opts.timeoutMs !== undefined ? Number(opts.timeoutMs) : 3000);
    if (isNodeObject(a)) {
      return tapBoundsGaussian(a.bounds, opts);
    }
    if (typeof a === "string" && /\.(png|jpg|jpeg|webp)$/i.test(a.trim())) {
      const hit = waitImage(a.trim(), timeoutMs, opts);
      return hit ? tapBoundsGaussian(hit, opts) : false;
    }
    const el = wait(a, timeoutMs);
    return el ? tapBoundsGaussian(el.bounds, opts) : false;
  }

  // --- Anti-Freeze 30s Page Change Fingerprint (AX Structure + 16x16 Center Perceptual Visual Hash) ---
  const POPCOUNT_NIBBLE = [0, 1, 1, 2, 1, 2, 2, 3, 1, 2, 2, 3, 2, 3, 3, 4];

  function hammingDistanceHex(hexA, hexB) {
    if (!hexA || !hexB || hexA.length !== hexB.length) return 0;
    let dist = 0;
    for (let i = 0; i < hexA.length; i++) {
      const a = parseInt(hexA.charAt(i), 16);
      const b = parseInt(hexB.charAt(i), 16);
      if (!isNaN(a) && !isNaN(b)) {
        dist += POPCOUNT_NIBBLE[(a ^ b) & 15];
      }
    }
    return dist;
  }

  function capturePageFingerprint() {
    const curBundle = currentApp();
    const rawNodes = node().maxDepth(16).visible(true).findAll();
    const parts = [];
    let count = 0;
    for (let i = 0; i < rawNodes.length && count < 65; i++) {
      const n = rawNodes[i];
      const b = n.bounds || {};
      // Exclude top 48pt status bar clock / battery / network strength changes
      if (Number(b.y || 0) < 48 && Number(b.height || 0) < 44) continue;
      count++;
      const qx = Math.round(Number(b.x || 0) / 10);
      const qy = Math.round(Number(b.y || 0) / 10);
      parts.push(`${n.type}|${n.id}|${n.text}|${n.value}|${qx},${qy}`);
    }
    const rawSig = parts.join(";");
    const nodeHash = (typeof crypto !== "undefined" && crypto.md5) ? crypto.md5(rawSig) : rawSig;
    const visualHash = (typeof __screenVisualHash === "function") ? __screenVisualHash() : "";
    return {
      ts: Date.now(),
      app: curBundle,
      nodeCount: count,
      nodeHash: nodeHash,
      visualHash: visualHash
    };
  }

  function hasPageChangedSince(prevFp) {
    if (!prevFp || typeof prevFp !== "object") return true;
    const nowFp = capturePageFingerprint();
    if (prevFp.app && nowFp.app && prevFp.app !== nowFp.app) {
      return true;
    }
    if (prevFp.nodeHash !== nowFp.nodeHash) {
      return true;
    }
    if (prevFp.visualHash && nowFp.visualHash) {
      return hammingDistanceHex(prevFp.visualHash, nowFp.visualHash) >= 4;
    }
    return false;
  }

  function waitPageChangeSince(baseFp, timeoutMs) {
    if (!baseFp || typeof baseFp !== "object") return waitPageChange(timeoutMs);
    if (hasPageChangedSince(baseFp)) return true;
    const ms = (timeoutMs === undefined) ? 30000 : Math.max(300, Number(timeoutMs));
    const deadline = Date.now() + ms;
    while (!isStopped() && Date.now() < deadline) {
      sleep(Math.min(700, Math.max(120, deadline - Date.now())));
      if (hasPageChangedSince(baseFp)) {
        return true;
      }
    }
    return false;
  }

  /**
   * Monitor page over `timeoutMs` (default 30000ms = 30s):
   * Returns `true` immediately as soon as the UI tree or visual canvas changes;
   * Returns `false` if the screen stays completely frozen/unchanged for the entire duration.
   */
  function waitPageChange(timeoutMs) {
    const baseFp = capturePageFingerprint();
    return waitPageChangeSince(baseFp, timeoutMs);
  }

  // --- Spatial Relative Element Lookup (rightOf / leftOf / below / above / near) ---
  function matchesRelativeFilter(candidate, filter) {
    if (!filter) return candidate.type !== "Application" && candidate.type !== "Window";
    if (isSelectorObject(filter) || (typeof filter === "object" && filter !== null)) return true;
    const f = String(filter);
    return candidate.type === f || nodeMatchesKeyword(candidate, f);
  }

  function findRelative(anchor, direction, filter, maxDistPt) {
    const base = isNodeObject(anchor) ? anchor : wait(anchor, 2000);
    if (!base) return null;
    const ab = base.bounds;
    const resolvedFilter = (filter && typeof filter === "object" && !isSelectorObject(filter))
      ? buildSelector(filter)
      : filter;
    const pool = isSelectorObject(resolvedFilter) ? resolvedFilter.findAll() : node().maxDepth(24).findAll();
    const limit = maxDistPt || 360;

    let best = null;
    let bestScore = Infinity;

    for (let i = 0; i < pool.length; i++) {
      const c = pool[i];
      if (c.uid === base.uid || !c.visible) continue;
      const cb = c.bounds;
      if (!cb || cb.width <= 0 || cb.height <= 0) continue;
      if (!matchesRelativeFilter(c, filter)) continue;

      const dx = cb.centerX - ab.centerX;
      const dy = cb.centerY - ab.centerY;
      let valid = false;
      let score = Infinity;

      if (direction === "right") {
        valid = dx > 8 && Math.abs(dy) <= Math.max(ab.height, cb.height) * 1.3;
        score = dx + Math.abs(dy) * 2.5;
      } else if (direction === "left") {
        valid = dx < -8 && Math.abs(dy) <= Math.max(ab.height, cb.height) * 1.3;
        score = Math.abs(dx) + Math.abs(dy) * 2.5;
      } else if (direction === "below") {
        valid = dy > 6 && Math.abs(dx) <= Math.max(ab.width, cb.width) * 1.4;
        score = dy + Math.abs(dx) * 2.0;
      } else if (direction === "above") {
        valid = dy < -6 && Math.abs(dx) <= Math.max(ab.width, cb.width) * 1.4;
        score = Math.abs(dy) + Math.abs(dx) * 2.0;
      } else {
        const dist = Math.hypot(dx, dy);
        valid = dist <= limit;
        score = dist;
      }

      if (valid && score <= limit * 2 && score < bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }

  function findRightOf(anchor, filter) { return findRelative(anchor, "right", filter); }
  function findLeftOf(anchor, filter) { return findRelative(anchor, "left", filter); }
  function findBelow(anchor, filter) { return findRelative(anchor, "below", filter); }
  function findAbove(anchor, filter) { return findRelative(anchor, "above", filter); }
  function findNear(anchor, filter, maxDistPt) { return findRelative(anchor, "near", filter, maxDistPt); }

  function clickRightOf(anchor, filter) { const n = findRightOf(anchor, filter); return n ? tapRectHuman(n.bounds) : false; }
  function clickLeftOf(anchor, filter) { const n = findLeftOf(anchor, filter); return n ? tapRectHuman(n.bounds) : false; }
  function clickBelow(anchor, filter) { const n = findBelow(anchor, filter); return n ? tapRectHuman(n.bounds) : false; }
  function clickAbove(anchor, filter) { const n = findAbove(anchor, filter); return n ? tapRectHuman(n.bounds) : false; }
  function clickNear(anchor, filter, maxDistPt) { const n = findNear(anchor, filter, maxDistPt); return n ? tapRectHuman(n.bounds) : false; }

  function readBelow(anchor, filter) { const n = findBelow(anchor, filter); return n ? (n.value || n.text || "") : ""; }
  function readRightOf(anchor, filter) { const n = findRightOf(anchor, filter); return n ? (n.value || n.text || "") : ""; }

  // =========================================================================
  // 4. Swipes, Custom Trajectory Slider Drag (`swipePath`), Feed & Input
  // =========================================================================
  function swipe(x1, y1, x2, y2, durationMs) {
    return gesture.swipe(x1, y1, x2, y2, durationMs || randInt(240, 380));
  }

  function swipePath(points, durationMs) {
    if (!Array.isArray(points) || points.length < 2) return false;
    return gesture.swipePath(points, durationMs || randInt(480, 780));
  }

  function dragSlider(startX, startY, distanceX, durationMs) {
    const sx = Number(startX);
    const sy = Number(startY);
    const dist = Number(distanceX);
    const dir = dist >= 0 ? 1 : -1;
    const overshoot = dir * randFloat(2.2, 4.8);
    const pts = [
      [sx, sy],
      [sx + dist * 0.16, sy + randFloat(-1.8, 1.8)],
      [sx + dist * 0.42, sy + randFloat(-2.8, 2.8)],
      [sx + dist * 0.72, sy + randFloat(-2.5, 2.5)],
      [sx + dist * 0.92, sy + randFloat(-1.6, 1.6)],
      [sx + dist + overshoot, sy + randFloat(-1.2, 1.2), randInt(45, 85)],
      [sx + dist, sy + randFloat(-0.6, 0.6), randInt(60, 110)]
    ];
    return swipePath(pts, durationMs || randInt(620, 960));
  }

  /**
   * 三阶贝塞尔拇指弧线拟人滑动：自动注入自然生理曲率 + Ease-Out 起手加速收尾阻尼采样 + 微米级生理抖动。
   */
  function humanSwipe(x1, y1, x2, y2, options) {
    const opts = (typeof options === "number") ? { durationMs: options } : (options || {});
    const sx = Number(x1), sy = Number(y1), ex = Number(x2), ey = Number(y2);
    const dx = ex - sx, dy = ey - sy;
    const dist = Math.max(1, Math.hypot(dx, dy));
    const nx = -dy / dist, ny = dx / dist;

    const side = (opts.curveSide !== undefined) ? Number(opts.curveSide) : (chance(0.72) ? 1 : -1);
    const curvature = (opts.curvature !== undefined) ? Number(opts.curvature) : randFloat(0.045, 0.125);
    const arc = dist * curvature * side;

    const c1x = sx + dx * randFloat(0.26, 0.36) + nx * arc * randFloat(0.75, 1.15);
    const c1y = sy + dy * randFloat(0.26, 0.36) + ny * arc * randFloat(0.75, 1.15);
    const c2x = sx + dx * randFloat(0.66, 0.78) + nx * arc * randFloat(0.45, 0.95);
    const c2y = sy + dy * randFloat(0.66, 0.78) + ny * arc * randFloat(0.45, 0.95);

    const steps = Math.min(18, Math.max(7, opts.steps || randInt(9, 13)));
    const jitter = (opts.jitter !== undefined) ? Number(opts.jitter) : 0.95;
    const sw = Number(device.width) || 375;
    const sh = Number(device.height) || 667;
    const pts = [];

    for (let i = 0; i <= steps; i++) {
      const u = i / steps;
      // Ease-out 参数映射：前段点距大速度快，尾段点距密自然减速防机械匀速
      const t = 1 - Math.pow(1 - u, 1.42);
      const mt = 1 - t;
      let px = mt * mt * mt * sx + 3 * mt * mt * t * c1x + 3 * mt * t * t * c2x + t * t * t * ex;
      let py = mt * mt * mt * sy + 3 * mt * mt * t * c1y + 3 * mt * t * t * c2y + t * t * t * ey;
      if (i > 0 && i < steps && jitter > 0) {
        px += randFloat(-jitter, jitter);
        py += randFloat(-jitter, jitter);
      }
      px = Math.min(sw - 2, Math.max(2, Math.round(px * 10) / 10));
      py = Math.min(sh - 2, Math.max(2, Math.round(py * 10) / 10));
      if (i === steps && opts.holdEndMs && opts.holdEndMs > 0) {
        pts.push([px, py, Math.round(opts.holdEndMs)]);
      } else {
        pts.push([px, py]);
      }
    }
    const dur = opts.durationMs || randInt(235, 395);
    return gesture.swipePath(pts, dur);
  }

  function swipeUp(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.46, 0.68);
    const x2 = x1 + randFloat(-20, 16);
    return humanSwipe(x1, device.height * (0.5 + r / 2), x2, device.height * (0.5 - r / 2), durationMs || randInt(240, 380));
  }

  function swipeDown(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.46, 0.68);
    const x2 = x1 + randFloat(-16, 20);
    return humanSwipe(x1, device.height * (0.5 - r / 2), x2, device.height * (0.5 + r / 2), durationMs || randInt(250, 395));
  }

  function swipeLeft(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    return humanSwipe(device.width * (0.5 + r / 2), y1, device.width * (0.5 - r / 2), y1 + randFloat(-14, 14), durationMs || randInt(225, 350));
  }

  function swipeRight(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    return humanSwipe(device.width * (0.5 - r / 2), y1, device.width * (0.5 + r / 2), y1 + randFloat(-14, 14), durationMs || randInt(225, 350));
  }

  function back() {
    const y = device.height * randFloat(0.42, 0.62);
    return gesture.swipe(randFloat(4, 12), y, device.width * randFloat(0.62, 0.78), y + randFloat(-10, 10), randInt(220, 320));
  }

  function nextVideo() {
    const x1 = device.width * randFloat(0.50, 0.74);
    const y1 = device.height * randFloat(0.73, 0.84);
    return humanSwipe(x1, y1, x1 + randFloat(-24, 14), device.height * randFloat(0.16, 0.27), randInt(215, 365));
  }

  function prevVideo() {
    const x1 = device.width * randFloat(0.48, 0.72);
    const y1 = device.height * randFloat(0.21, 0.31);
    return humanSwipe(x1, y1, x1 + randFloat(-16, 20), device.height * randFloat(0.74, 0.85), randInt(225, 370));
  }

  function scrollWait(target, maxSwipes) {
    const limit = (maxSwipes === undefined) ? 5 : Math.max(1, Number(maxSwipes));
    for (let i = 0; i <= limit && !isStopped(); i++) {
      const hit = wait(target, 700);
      if (hit) return hit;
      if (i < limit) {
        swipeUp(0.48);
        sleepRandom(550, 900);
      }
    }
    return null;
  }

  function scrollClick(target, maxSwipes) {
    const hit = scrollWait(target, maxSwipes);
    return hit ? tapRectHuman(hit.bounds) : false;
  }

  function input(targetOrText, maybeText) {
    if (maybeText === undefined) {
      return gesture.inputText(String(targetOrText ?? ""));
    }
    if (!click(targetOrText, 3000)) return false;
    sleepRandom(280, 480);
    return gesture.inputText(String(maybeText ?? ""));
  }

  /**
   * 生物拟人节奏分段打字（规避 TikTok/社媒评论框与私信框的剪贴板粘贴风控检测，安全处理 Emoji 代理对）
   */
  function humanType(targetOrText, maybeText, maybeOpts) {
    let rawText = "";
    let opts = {};
    if (maybeText === undefined || (typeof maybeText === "object" && maybeText !== null && !Array.isArray(maybeText))) {
      rawText = String(targetOrText ?? "");
      opts = maybeText || {};
    } else {
      opts = maybeOpts || {};
      if (!humanTap(targetOrText, opts.timeoutMs || 3000)) return false;
      sleepRandom(260, 460);
      rawText = String(maybeText ?? "");
    }
    const finalText = (opts.spintax === false) ? rawText : spintax(rawText);
    const chars = Array.from(finalText);
    if (chars.length === 0) return true;
    const minGap = Math.max(15, Number(opts.minDelayMs || 45));
    const maxGap = Math.max(minGap + 10, Number(opts.maxDelayMs || 135));
    let idx = 0;
    while (idx < chars.length && !isStopped()) {
      const burst = (chars.length - idx >= 2 && chance(0.28) && /^[a-zA-Z0-9]$/.test(chars[idx]) && /^[a-zA-Z0-9]$/.test(chars[idx + 1])) ? 2 : 1;
      const chunk = chars.slice(idx, idx + burst).join("");
      if (!gesture.inputText(chunk)) return false;
      idx += burst;
      if (idx < chars.length) {
        const isPausePunct = /[ ,.!?;:，。！？；：\n]/.test(chunk);
        sleepRandom(isPausePunct ? minGap + 65 : minGap, isPausePunct ? maxGap + 150 : maxGap);
      }
    }
    return true;
  }

  function getClipboard() { return sys.getClipboard(); }
  function setClipboard(text) { return sys.setClipboard(String(text ?? "")); }

  function paste(targetOrText, maybeText) {
    let text = "";
    let field = null;
    if (maybeText === undefined) {
      text = String(targetOrText ?? "");
      field = node().type("TextField").findOne(0)
        || node().type("TextView").findOne(0)
        || node().type("SearchField").findOne(0);
    } else {
      field = isNodeObject(targetOrText) ? targetOrText : wait(targetOrText, 3000);
      if (!field) return false;
      tapRectHuman(field.bounds, 2);
      sleepRandom(260, 420);
      text = String(maybeText ?? "");
    }
    setClipboard(text);
    if (field && field.bounds) {
      gesture.longPress(field.bounds.centerX, field.bounds.centerY, 620);
      sleepRandom(300, 480);
    }
    if (clickAny(["Paste", "粘贴", "貼上"])) {
      return true;
    }
    return gesture.inputText(text);
  }

  function clearInput(target) {
    let existingLen = 36;
    if (target !== undefined) {
      const el = isNodeObject(target) ? target : wait(target, 2500);
      if (!el) return false;
      existingLen = Math.max(36, String(el.value || el.text || "").length + 8);
      const b = el.bounds || {};
      // 点击输入框右侧尾端（优先点中内置清除 ⊗ 按钮或将光标定位在文本末尾）
      if (b.width > 44) {
        tapPointHuman(b.x + b.width - 14, b.centerY, 1.5);
      } else {
        tapRectHuman(b, 2);
      }
      sleepRandom(200, 340);
      // 若传入的是静态节点快照对象，直接通过其 id/type 重新抓取实时节点判断 value 是否已清空
      let fresh = null;
      if (isNodeObject(target)) {
        if (el.id) fresh = node().id(el.id).findOne(0);
        else if (el.type) fresh = node().type(el.type).findOne(0);
      } else {
        fresh = wait(target, 0);
      }
      if (fresh && String(fresh.value || "") === "") return true;
    }
    if (clickAny(["Clear text", "清除文本", "清除文字"])) return true;
    return gesture.inputText("\b".repeat(Math.min(140, existingLen)));
  }

  // =========================================================================
  // 5. App Control (`startApp`/`stopApp`/`currentApp`/`clearRecentApps`), VPN, Album & IP
  // =========================================================================
  function openApp(nameOrBundleId, waitMs) {
    const candidates = resolveBundles(nameOrBundleId);
    for (let i = 0; i < candidates.length; i++) {
      if (app.launch(candidates[i])) {
        const w = (waitMs === undefined) ? 1500 : Number(waitMs);
        if (w > 0) sleep(w);
        return true;
      }
    }
    return false;
  }
  const startApp = openApp;

  function killApp(nameOrBundleId) {
    const candidates = resolveBundles(nameOrBundleId);
    let anyOk = false;
    for (let i = 0; i < candidates.length; i++) {
      if (app.terminate(candidates[i])) anyOk = true;
    }
    return anyOk;
  }
  const stopApp = killApp;

  function restartApp(nameOrBundleId, waitMs) {
    killApp(nameOrBundleId);
    sleep(600);
    return openApp(nameOrBundleId, (waitMs === undefined) ? 2500 : waitMs);
  }

  function currentAppInfo() {
    if (app && typeof app.currentInfo === "function") {
      const info = app.currentInfo() || {};
      return {
        bundleId: String(info.bundleId || ""),
        name: String(info.name || ""),
        pid: Number(info.pid || 0)
      };
    }
    return { bundleId: String(app.currentBundleId() || ""), name: "", pid: 0 };
  }

  function currentApp() {
    const info = currentAppInfo();
    return info.bundleId || String(app.currentBundleId() || "");
  }

  /**
   * Swipe up in iOS App Switcher to clean recent background apps:
   * - Automatically double-presses Home button on iPhone 7 / 6s Plus, or bottom-edge hover-drag on Face ID iPhones;
   * - Automatically detects & skips iAutoJS's own card so the runner never kills itself!
   */
  function triggerAppSwitcherGesture(w, h, hasHome) {
    if (hasHome) {
      gesture.pressKey("home");
      sleep(85);
      gesture.pressKey("home");
    } else {
      // 全面屏底部上滑并停顿 260ms 唤起后台多任务卡片
      swipePath([
        [w * 0.5, h - 3],
        [w * 0.5, h * 0.78],
        [w * 0.5, h * 0.62, 260]
      ], 680);
    }
    sleep(900);
  }

  function clearRecentApps(maxCount) {
    const limit = Math.max(1, Number(maxCount === undefined ? 6 : maxCount));
    const w = device.width;
    const h = device.height;
    const hasHome = Boolean(device && device.hasHomeButton);
    const selfBid = String((device && device.appBundleId) || "com.iautojs").toLowerCase();
    const selfName = String((device && device.appName) || "iautojs").toLowerCase();

    triggerAppSwitcherGesture(w, h, hasHome);

    let cleared = 0;
    let skippedSelf = 0;
    let retriedInvoke = false;

    for (let step = 0; step < limit + 3 && cleared < limit && !isStopped(); step++) {
      const nodes = node().includeSystemAlerts(true).maxDepth(16).findAll();
      let centerHasSelf = false;
      let anyCardFound = false;

      for (let i = 0; i < nodes.length; i++) {
        const n = nodes[i];
        const b = n.bounds || {};
        const txtLower = `${n.id || ""} ${n.label || ""} ${n.title || ""} ${n.text || ""}`.toLowerCase();
        // 排除全屏桌面容器本身，匹配真实应用切换卡片
        if (b.width > w * 0.30 && b.width < w * 0.96 && b.height > h * 0.22 && b.height < h * 0.92) {
          anyCardFound = true;
        }
        const isSelfText = txtLower.indexOf("iautojs") !== -1
          || txtLower.indexOf("com.iautojs") !== -1
          || (selfBid && txtLower.indexOf(selfBid) !== -1)
          || (selfName && txtLower.indexOf(selfName) !== -1);
        if (isSelfText && b.centerX >= w * 0.16 && b.centerX <= w * 0.84) {
          centerHasSelf = true;
        }
      }

      if (!anyCardFound) {
        if (step === 0 && !retriedInvoke) {
          retriedInvoke = true;
          triggerAppSwitcherGesture(w, h, hasHome);
          step--;
          continue;
        }
        // 未检测到后台卡片（可能已全部清空或未进入切换器），立即退出，绝不在桌面上盲滑！
        break;
      }

      if (centerHasSelf) {
        skippedSelf++;
        if (skippedSelf >= 2) break;
        gesture.swipe(w * 0.22, h * 0.52, w * 0.82, h * 0.52, 260);
        sleep(480);
        continue;
      }

      const sx = w * randFloat(0.46, 0.55);
      gesture.swipe(sx, h * 0.66, sx + randFloat(-10, 10), h * 0.08, randInt(190, 250));
      cleared++;
      sleepRandom(380, 560);
    }

    home();
    sleep(450);
    return cleared;
  }

  function openLink(url, waitMs) {
    const ok = app.openURL(String(url));
    if (ok) sleep((waitMs === undefined) ? 1500 : Number(waitMs));
    return ok;
  }

  function home() { return gesture.pressKey("home"); }
  function lock() { return gesture.pressKey("lock"); }
  function vibrate() { sys.vibrate(); }

  // --- Media Album Split Save (`saveImageToAlbum`, `saveVideoToAlbum`), `clearAllPhotos` & `modifyFileMD5` ---
  function saveToAlbum(source) { return sys.saveToAlbum(String(source ?? "")); }
  function saveImageToAlbum(source) { return sys.saveImageToAlbum(String(source ?? "")); }
  function saveVideoToAlbum(source, timeoutSec) {
    return sys.saveVideoToAlbum(String(source ?? ""), timeoutSec === undefined ? 90 : Number(timeoutSec));
  }
  function cleanAlbum(keepLastN) { return sys.cleanAlbum(keepLastN === undefined ? 0 : Number(keepLastN)); }
  function clearAllPhotos() { return sys.clearAllPhotos(); }
  function modifyFileMD5(path) { return sys.modifyFileMD5(String(path ?? "")); }

  // --- VPN Millisecond Tunnel Detection, Dual-Channel Switch (`vpnOn`/`vpnOff`) & Cellular IP Reset ---
  function getVpnInfo() {
    if (typeof __detectVPN === "function") {
      const info = __detectVPN() || {};
      const list = Array.isArray(info.interfaces)
        ? info.interfaces
        : (Array.isArray(info.ipv4Tunnels) ? info.ipv4Tunnels : []);
      return {
        active: Boolean(info.active),
        interfaces: list,
        loopbackActive: Boolean(info.loopbackActive)
      };
    }
    return { active: false, interfaces: [], loopbackActive: false };
  }

  function isVpnActive() {
    return getVpnInfo().active;
  }

  function waitVpnState(expected, timeoutMs) {
    const deadline = Date.now() + Math.max(500, Number(timeoutMs || 4000));
    while (!isStopped() && Date.now() < deadline) {
      if (isVpnActive() === expected) return true;
      sleep(250);
    }
    return isVpnActive() === expected;
  }

  function isSwitchNodeOn(sw) {
    if (!sw) return false;
    const valStr = String(sw.value ?? "").trim().toLowerCase();
    return valStr === "1" || valStr === "true" || valStr === "on" || valStr === "已开启" || valStr === "開啟";
  }

  function tapSwitchToggle(sw) {
    if (!sw || !sw.bounds) return false;
    const b = sw.bounds;
    // iOS 设置中的 Switch 控件 bounds 往往横跨整行，必须点击右侧滑块主体位置才能可靠切换
    if (b.width > 95) {
      return tapPointHuman(b.x + b.width - 28, b.centerY, 2.0);
    }
    return tapRectHuman(b, 2);
  }

  function setVpn(enable, options) {
    const target = Boolean(enable);
    const rawOpts = options || {};
    const prevApp = currentApp();
    let returnTarget = "";
    if (rawOpts.returnApp === false) {
      returnTarget = "";
    } else if (typeof rawOpts.returnApp === "string" && rawOpts.returnApp.trim()) {
      returnTarget = rawOpts.returnApp.trim();
    } else if (prevApp && prevApp.indexOf("Preferences") === -1 && prevApp.toLowerCase().indexOf("iautojs") === -1) {
      returnTarget = prevApp;
    }

    if (isVpnActive() === target) {
      if (returnTarget && currentApp() !== returnTarget) openApp(returnTarget, 1000);
      return true;
    }

    const via = String(rawOpts.via || "auto").toLowerCase();

    // Channel 1: Instant Shadowrocket URL Scheme (0.5s toggle)
    if (via === "auto" || via === "shadowrocket") {
      const scheme = target ? "shadowrocket://connect" : "shadowrocket://disconnect";
      if (app.openURL(scheme)) {
        if (waitVpnState(target, 3800)) {
          if (returnTarget) openApp(returnTarget, 1200);
          return true;
        }
      }
    }

    // Channel 2: Universal iOS Settings -> VPN Native Switch fallback
    if (via === "auto" || via === "settings") {
      if (!app.openURL("App-Prefs:root=General&path=VPN")) {
        openApp("settings", 1300);
      } else {
        sleep(1300);
      }

      let vpnSwitch = findRightOf("VPN", "Switch") || node().type("Switch").textContains("VPN").findOne(1200);
      if (!vpnSwitch) {
        if (click("VPN", 1800)) {
          sleep(1000);
          vpnSwitch = node().type("Switch").findOne(1500);
        }
      }

      if (vpnSwitch) {
        if (isSwitchNodeOn(vpnSwitch) !== target) {
          tapSwitchToggle(vpnSwitch);
        }
        const ok = waitVpnState(target, 5500);
        if (returnTarget) openApp(returnTarget, 1200);
        return ok;
      }
    }

    if (returnTarget) openApp(returnTarget, 1000);
    return isVpnActive() === target;
  }

  function vpnOn(options) { return setVpn(true, options); }
  function vpnOff(options) { return setVpn(false, options); }

  function resetCellularIP(offSeconds) {
    const offSec = Math.max(3, Number(offSeconds === undefined ? 6 : offSeconds));
    const prevApp = currentApp();
    if (!app.openURL("App-Prefs:")) {
      openApp("settings", 1400);
    } else {
      sleep(1400);
    }

    const airplaneKeywords = ["飞行模式", "飛航模式", "Airplane Mode", "Aeroplane Mode", "Airplane", "Aeroplane", "機内モード"];
    const findAirplaneSwitch = function () {
      for (let i = 0; i < airplaneKeywords.length; i++) {
        const kw = airplaneKeywords[i];
        const hit = node().type("Switch").textContains(kw).findOne(0) || findRightOf(kw, "Switch");
        if (hit) return hit;
      }
      return null;
    };

    let sw = findAirplaneSwitch();
    // 若系统设置停留在二级子页面，先尝试左滑退回设置根页并滚回顶部
    for (let attempt = 0; !sw && attempt < 2 && !isStopped(); attempt++) {
      back();
      sleep(550);
      swipeDown(0.55);
      sleep(550);
      sw = findAirplaneSwitch();
    }
    if (!sw) {
      log("[resetCellularIP] Airplane Mode switch not found in Settings");
      return false;
    }

    // 1. 开启飞行模式并严格确认已处于开启态
    if (!isSwitchNodeOn(sw)) {
      tapSwitchToggle(sw);
      sleep(550);
      const verifyOn = findAirplaneSwitch();
      if (verifyOn && !isSwitchNodeOn(verifyOn)) {
        tapSwitchToggle(verifyOn);
      }
    }
    log(`[resetCellularIP] Airplane Mode ON for ${offSec}s to release base-station IP...`);
    sleep(offSec * 1000);

    // 2. 关闭飞行模式并严格确认已关闭（绝不误将未开启切为断网）
    let swOff = findAirplaneSwitch() || sw;
    if (isSwitchNodeOn(swOff)) {
      tapSwitchToggle(swOff);
      sleep(600);
      const verifyOff = findAirplaneSwitch();
      if (verifyOff && isSwitchNodeOn(verifyOff)) {
        tapSwitchToggle(verifyOff);
      }
    }
    log("[resetCellularIP] Airplane Mode OFF, waiting for cellular registration...");
    let reconnected = false;
    const recoverDeadline = Date.now() + 10000;
    while (!isStopped() && Date.now() < recoverDeadline) {
      sleep(1200);
      const probe = checkIP(2500);
      if (probe && probe.ok) {
        reconnected = true;
        break;
      }
    }
    if (!reconnected) {
      log("[resetCellularIP] Warning: cellular IP probe did not recover within 10s");
    }

    if (prevApp && prevApp.indexOf("Preferences") === -1 && prevApp.toLowerCase().indexOf("iautojs") === -1) {
      openApp(prevApp, 1200);
    }
    return reconnected;
  }

  function totp(secret) { return sys.totp(String(secret ?? "")); }
  function totpFresh(secret, minRemainSec) {
    const minSec = (minRemainSec === undefined) ? 4 : Math.max(1, Number(minRemainSec));
    const rem = sys.totpRemaining();
    if (rem <= minSec) {
      log(`[2FA] TOTP expiring in ${rem}s, waiting for fresh cycle...`);
      sleep((rem + 1) * 1000);
    }
    return sys.totp(String(secret ?? ""));
  }

  function checkIP(timeoutMs) {
    const t = timeoutMs || 6000;
    const endpoints = [
      {
        url: "https://ipinfo.io/json",
        parse: function (j) { return { ip: j.ip, country: j.country, region: j.region || "", city: j.city || "", isp: j.org || "" }; }
      },
      {
        url: "https://api.ip.sb/geoip",
        parse: function (j) { return { ip: j.ip, country: j.country_code, region: j.region || "", city: j.city || "", isp: j.isp || j.organization || "" }; }
      },
      {
        url: "https://ipwho.is/",
        parse: function (j) { return { ip: j.ip, country: j.country_code, region: j.region || "", city: j.city || "", isp: (j.connection && j.connection.isp) || "" }; }
      }
    ];
    for (let i = 0; i < endpoints.length; i++) {
      const resp = http.get(endpoints[i].url, { "Accept": "application/json" }, t);
      if (resp && resp.ok && resp.body) {
        try {
          const data = endpoints[i].parse(JSON.parse(resp.body));
          if (data.ip && data.country) {
            return { ok: true, ip: data.ip, country: String(data.country).toUpperCase(), region: data.region, city: data.city, isp: data.isp };
          }
        } catch (_) {}
      }
    }
    return { ok: false, ip: "", country: "", region: "", city: "", isp: "" };
  }

  function ensureCountry(expected) {
    const allowed = (Array.isArray(expected) ? expected : [expected]).map(function (x) { return String(x).trim().toUpperCase(); });
    const info = checkIP(6500);
    if (!info.ok) {
      abort("Network/Proxy check failed (cannot resolve exit IP)");
    }
    if (allowed.indexOf(info.country) === -1) {
      abort(`Exit IP country mismatch! Expected [${allowed.join(",")}], got ${info.country} (${info.ip})`);
    }
    log(`[IP Guard] OK -> ${info.ip} (${info.country} / ${info.city})`);
    return info;
  }

  // =========================================================================
  // 6. Accelerate Template Matching (`findImage`/`clickImageRandom`), QR Code, OCR & Color
  // =========================================================================
  function setOcrLang(langs) { ocr.setLang(langs); }
  function setOcrMode(mode) { ocr.setMode(String(mode || "accurate")); }
  function ocrAll(regionOrOpts) { return regionOrOpts ? ocr.recognize(regionOrOpts) : ocr.recognize(); }
  function ocrFind(text, timeoutMs, regionOrOpts) {
    return ocr.findText(String(text), timeoutMs || 0, regionOrOpts);
  }
  function ocrClick(text, timeoutMs, regionOrOpts) {
    const item = ocr.findText(String(text), (timeoutMs === undefined) ? 3000 : timeoutMs, regionOrOpts);
    return item && item.bounds ? tapRectHuman(item.bounds, 4) : false;
  }

  function findImage(templatePath, options) {
    return images.findImage(String(templatePath), options);
  }

  function findAllImages(templatePath, options) {
    return images.findAllImages(String(templatePath), options);
  }

  function existsImage(templatePath, options) {
    return Boolean(images.findImage(String(templatePath), options));
  }

  function waitImage(templatePath, timeoutMs, options) {
    let ms = 4000;
    let opts = options;
    if (typeof timeoutMs === "object" && timeoutMs !== null) {
      opts = timeoutMs;
      ms = 4000;
    } else if (timeoutMs !== undefined) {
      ms = Math.max(0, Number(timeoutMs));
    }
    const deadline = Date.now() + ms;
    do {
      const hit = images.findImage(String(templatePath), opts);
      if (hit) return hit;
      if (ms === 0 || Date.now() >= deadline) break;
      sleep(220);
    } while (!isStopped() && Date.now() < deadline);
    return null;
  }

  function clickImage(templatePath, timeoutMs, options) {
    let ms = 3000;
    let opts = options;
    if (typeof timeoutMs === "object" && timeoutMs !== null) {
      opts = timeoutMs;
      ms = 3000;
    } else if (typeof timeoutMs === "number") {
      ms = timeoutMs;
    }
    const hit = waitImage(templatePath, ms, opts);
    return hit ? tapRectHuman(hit, 4) : false;
  }

  /**
   * Template matching + Random point click within the matched image bounds (anti-risk detection).
   */
  function clickImageRandom(templatePath, timeoutMs, options) {
    let ms = 3000;
    let opts = options;
    if (typeof timeoutMs === "object" && timeoutMs !== null) {
      opts = timeoutMs;
      ms = 3000;
    } else if (typeof timeoutMs === "number") {
      ms = timeoutMs;
    }
    const hit = waitImage(templatePath, ms, opts);
    if (!hit) return false;
    const pad = (opts && opts.paddingRatio !== undefined) ? opts.paddingRatio : 0.18;
    return tapRectRandomRange(hit, pad);
  }

  function scanQRCode(region) {
    if (typeof __scanQRCode !== "function") return null;
    const res = region ? __scanQRCode(region) : __scanQRCode();
    return res || null;
  }

  function generateQRCode(text, options) {
    if (!images || typeof images.generateQRCode !== "function") {
      return { ok: false, error: "generateQRCode unavailable" };
    }
    const opts = (typeof options === "string") ? { path: options } : (options || {});
    const res = images.generateQRCode(String(text ?? ""), opts);
    if (res && res.ok && opts.saveToAlbum && res.path) {
      const saved = saveImageToAlbum(res.path);
      return Object.assign({}, res, { savedToAlbum: Boolean(saved) });
    }
    return res;
  }

  function findSliderGap(regionOrOptions) {
    if (!images || typeof images.findSliderGap !== "function") return null;
    return regionOrOptions !== undefined ? images.findSliderGap(regionOrOptions) : images.findSliderGap();
  }

  /**
   * 一键全自动拟人过拼图滑块验证码（内置 Sobel 凹槽缺口测距 + 过冲微回拉轨迹 + 失败自动呼叫云控大屏人工代滑）
   */
  function solveSlider(sliderTarget, puzzleRegion, options) {
    const opts = Object.assign({
      retries: 2,
      offsetX: 0,
      puzzleOffsetLeftPt: 0,
      fallbackHuman: true,
      reason: "检测到拼图滑块验证码，请协助滑动放行"
    }, options || {});

    function resolveSliderOrigin(target) {
      if (Array.isArray(target) && target.length >= 2) {
        return { cx: Number(target[0]), cy: Number(target[1]), leftX: Number(target[0]) - 22, width: 44 };
      }
      if (target && typeof target === "object" && typeof target.x === "number" && typeof target.y === "number" && !isNodeObject(target) && !isSelectorObject(target)) {
        const w = Number(target.width || 44);
        return { cx: Number(target.x), cy: Number(target.y), leftX: Number(target.x) - w * 0.5, width: w };
      }
      if (typeof target === "string" && /\.(png|jpg|jpeg|webp)$/i.test(target.trim())) {
        const hit = waitImage(target.trim(), 2500);
        if (!hit) return null;
        return { cx: Number(hit.centerX), cy: Number(hit.centerY), leftX: Number(hit.x), width: Number(hit.width || 44) };
      }
      if (target) {
        const el = isNodeObject(target) ? target : wait(target, 2500);
        if (!el || !el.bounds) return null;
        return { cx: Number(el.bounds.centerX), cy: Number(el.bounds.centerY), leftX: Number(el.bounds.x), width: Number(el.bounds.width || 44) };
      }
      return null;
    }

    const maxTries = Math.max(1, Number(opts.retries || 2));
    for (let attempt = 1; attempt <= maxTries && !isStopped(); attempt++) {
      const btn = resolveSliderOrigin(sliderTarget);
      if (!btn) break;

      const gapOpts = Object.assign({}, opts);
      if (Array.isArray(puzzleRegion)) gapOpts.region = puzzleRegion;
      else if (puzzleRegion && typeof puzzleRegion === "object") Object.assign(gapOpts, puzzleRegion);

      const gap = findSliderGap(gapOpts);
      if (!gap) break;

      const startPieceLeft = (opts.puzzleOffsetLeftPt > 0) ? Number(opts.puzzleOffsetLeftPt) : btn.leftX;
      let dist = (gap.gapLeftX !== undefined)
        ? (Number(gap.gapLeftX) - startPieceLeft + Number(opts.offsetX || 0))
        : (Number(gap.x) - btn.cx + Number(opts.offsetX || 0));
      dist = Math.max(28, Math.min(device.width * 0.88, dist));

      const baseFp = capturePageFingerprint();
      dragSlider(btn.cx + randFloat(-3, 3), btn.cy + randFloat(-3, 3), dist, randInt(640, 980));
      sleepRandom(1250, 1750);

      const isCoordinateTarget = Array.isArray(sliderTarget) || (
        sliderTarget && typeof sliderTarget === "object" && !isNodeObject(sliderTarget) &&
        sliderTarget.x !== undefined && sliderTarget.y !== undefined
      );
      const stillThere = isCoordinateTarget ? !hasPageChangedSince(baseFp) : Boolean(resolveSliderOrigin(sliderTarget));
      if (!stillThere) {
        return { ok: true, method: "auto", distance: Math.round(dist * 10) / 10, attempts: attempt, gap: gap };
      }
    }

    if (opts.fallbackHuman) {
      const approved = requestHuman(opts.reason, opts.humanTimeoutMs || 300000);
      return { ok: Boolean(approved), method: "human", attempts: maxTries };
    }
    return { ok: false, method: "auto", attempts: maxTries };
  }

  function screenshot(savePath, region, quality) {
    return images.screenshot(savePath, region, quality === undefined ? 0.85 : quality);
  }

  function parseOffsets(offsets) {
    if (Array.isArray(offsets)) return offsets;
    if (typeof offsets !== "string" || !offsets.trim()) return [];
    return offsets.split(",").map(function (seg) {
      const p = seg.trim().split("|");
      return p.length >= 3 ? [Number(p[0]), Number(p[1]), p[2].trim()] : null;
    }).filter(Boolean);
  }

  function getColor(x, y) { return images.getColor(x, y); }
  function matchColor(x, y, hex, sim) { return images.matchColor(x, y, String(hex), sim || 0.92); }
  function findColor(hex, region, sim) {
    const opts = { similarity: sim || 0.92 };
    if (region) opts.region = region;
    return images.findColor(String(hex), opts);
  }
  function findColors(firstHex, offsets, region, sim) {
    const opts = { similarity: sim || 0.92 };
    if (region) opts.region = region;
    return images.findMultiColor(String(firstHex), parseOffsets(offsets), opts);
  }
  function clickColor(hex, region, sim) {
    const pt = findColor(hex, region, sim);
    return pt ? tapPointHuman(pt.x, pt.y, 2) : false;
  }
  function clickColors(firstHex, offsets, region, sim) {
    const pt = findColors(firstHex, offsets, region, sim);
    return pt ? tapPointHuman(pt.x, pt.y, 2.5) : false;
  }

  // =========================================================================
  // 7. File Queue, Deduplication Set, Binary Base64 & CSV Reporting (fs.*)
  // =========================================================================
  const fs = {
    exists: function (p) { return __fsNative.exists(String(p)); },
    read: function (p) { return __fsNative.read(String(p)); },
    readBase64: function (p) { return __fsNative.readBase64(String(p)); },
    write: function (p, content) { return __fsNative.write(String(p), String(content ?? "")); },
    writeBase64: function (p, b64) { return __fsNative.writeBase64(String(p), String(b64 ?? "")); },
    append: function (p, content) { return __fsNative.append(String(p), String(content ?? "")); },
    remove: function (p) { return __fsNative.remove(String(p)); },
    list: function (dir) { return __fsNative.list(dir ? String(dir) : ""); },

    readLines: function (p, preserveSpaces) {
      const raw = __fsNative.read(String(p));
      if (!raw) return [];
      return raw.split(/\r?\n/).map(function (s) {
        return preserveSpaces ? s : s.trim();
      }).filter(function (s) { return s.length > 0; });
    },
    writeLines: function (p, lines) {
      const arr = Array.isArray(lines) ? lines : [];
      return __fsNative.write(String(p), arr.join("\n") + (arr.length ? "\n" : ""));
    },
    appendLine: function (p, line) {
      return __fsNative.append(String(p), String(line ?? "") + "\n");
    },
    popLine: function (p) {
      if (typeof __fsNative.popLine === "function") {
        return __fsNative.popLine(String(p));
      }
      const lines = fs.readLines(p);
      if (lines.length === 0) return null;
      const first = lines.shift();
      fs.writeLines(p, lines);
      return first;
    },
    hasItem: function (p, item) {
      const target = String(item).trim();
      return fs.readLines(p).indexOf(target) !== -1;
    },
    addUnique: function (p, item) {
      if (typeof __fsNative.addUnique === "function") {
        return __fsNative.addUnique(String(p), String(item ?? ""));
      }
      const target = String(item).trim();
      if (!target || fs.hasItem(p, target)) return false;
      return fs.appendLine(p, target);
    },
    readJSON: function (p, defaultVal) {
      const raw = __fsNative.read(String(p));
      if (!raw) return (defaultVal === undefined) ? null : defaultVal;
      try { return JSON.parse(raw); } catch (_) { return (defaultVal === undefined) ? null : defaultVal; }
    },
    writeJSON: function (p, data) {
      return __fsNative.write(String(p), JSON.stringify(data, null, 2));
    },
    appendCSV: function (p, rowArray) {
      const target = String(p);
      const needBom = !__fsNative.exists(target);
      const cells = (Array.isArray(rowArray) ? rowArray : [rowArray]).map(function (v) {
        let s = String(v ?? "");
        // 防 Excel 公式注入（=, +, -, @ 开头前置单引号）
        if (/^[=+\-@\t\r]/.test(s)) {
          s = "'" + s;
        }
        return /[",\r\n]/.test(s) ? ('"' + s.replace(/"/g, '""') + '"') : s;
      });
      const line = (needBom ? "\uFEFF" : "") + cells.join(",") + "\n";
      return __fsNative.append(target, line);
    }
  };

  // =========================================================================
  // 8. Multi-File Encrypted Package require(), Dynamic `ui.getConfig()`, `threads.*` & Cloud
  // =========================================================================
  const __moduleCache = {};

  function normalizeModulePath(baseDir, reqPath) {
    const raw = String(reqPath || "").trim().replace(/\\/g, "/");
    if (!raw) return "";
    const combined = (raw.startsWith("./") || raw.startsWith("../")) && baseDir
      ? (baseDir + "/" + raw)
      : raw;
    const segs = combined.split("/");
    const stack = [];
    for (let i = 0; i < segs.length; i++) {
      const s = segs[i];
      if (!s || s === ".") continue;
      if (s === "..") {
        if (stack.length > 0) stack.pop();
      } else {
        stack.push(s);
      }
    }
    return stack.join("/");
  }

  function loadRawModuleBundle(normKey) {
    const candidates = [normKey];
    if (!/\.(js|json)$/i.test(normKey)) {
      candidates.push(normKey + ".js", normKey + ".json", normKey + "/index.js");
    }
    for (let i = 0; i < candidates.length; i++) {
      const cand = candidates[i];
      if (__privateReadModuleScript) {
        const hit = __privateReadModuleScript(cand);
        if (hit) {
          if (typeof hit === "string") return { resolvedPath: cand, code: hit };
          if (typeof hit === "object" && hit.code) {
            return { resolvedPath: String(hit.resolvedPath || cand), code: String(hit.code) };
          }
        }
      }
      const fallbackCode = __fsNative.readScript(cand);
      if (fallbackCode) return { resolvedPath: cand, code: fallbackCode };
    }
    return null;
  }

  function createRequire(currentDir) {
    return function localRequire(moduleName) {
      const normKey = normalizeModulePath(currentDir, moduleName);
      if (!normKey) throw new Error("Empty require() path");
      if (__moduleCache[normKey]) return __moduleCache[normKey].exports;

      const loaded = loadRawModuleBundle(normKey);
      if (!loaded || !loaded.code) {
        throw new Error(`Module not found: "${normKey}"`);
      }
      const canonicalKey = normalizeModulePath("", loaded.resolvedPath || normKey) || normKey;
      if (__moduleCache[canonicalKey]) {
        __moduleCache[normKey] = __moduleCache[canonicalKey];
        return __moduleCache[canonicalKey].exports;
      }

      const mod = { exports: {} };
      __moduleCache[canonicalKey] = mod;
      __moduleCache[normKey] = mod;
      if (/\.json$/i.test(canonicalKey)) {
        try {
          mod.exports = JSON.parse(String(loaded.code).replace(/^\uFEFF/, ""));
          return mod.exports;
        } catch (jsonErr) {
          delete __moduleCache[canonicalKey];
          delete __moduleCache[normKey];
          throw jsonErr;
        }
      }
      const slashIdx = canonicalKey.lastIndexOf("/");
      const nextDir = slashIdx >= 0 ? canonicalKey.slice(0, slashIdx) : "";
      try {
        const wrapper = new Function(
          "exports", "module", "require", "__filename", "__dirname",
          loaded.code + "\n//# sourceURL=" + canonicalKey
        );
        wrapper(mod.exports, mod, createRequire(nextDir), canonicalKey, nextDir);
        return mod.exports;
      } catch (err) {
        delete __moduleCache[canonicalKey];
        delete __moduleCache[normKey];
        throw err;
      }
    };
  }
  const rootEntryDir = (typeof __entryModuleDir === "string") ? __entryModuleDir : "";
  const require = createRequire(rootEntryDir);

  const ui = {
    getConfig: function (defaults) {
      const pkgCfg = (typeof __getUIConfig === "function") ? (__getUIConfig() || {}) : {};
      const cloudCfg = (typeof __cloudGetConfig === "function") ? (__cloudGetConfig() || {}) : {};
      return Object.assign({}, defaults || {}, pkgCfg, cloudCfg);
    },
    get: function (key, defaultValue) {
      const all = ui.getConfig();
      return (all && all[key] !== undefined) ? all[key] : defaultValue;
    },
    getLicense: function () {
      return (typeof __getLicenseInfo === "function") ? (__getLicenseInfo() || { licensed: true, mode: "free" }) : { licensed: true, mode: "free" };
    }
  };

  const threads = {
    start: function (fn, initData) {
      if (typeof fn !== "function") {
        throw new Error("threads.start(fn, initData?) requires a function argument");
      }
      if (typeof __threadsNative === "undefined") return null;
      let src = fn.toString().trim();
      if (!/^function\b/.test(src) && !/^async\s+function\b/.test(src) && !/^(\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>/.test(src) && !/^async\s+(\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>/.test(src)) {
        if (/^async\s+[A-Za-z_$]/.test(src)) {
          src = "async function " + src.replace(/^async\s+/, "");
        } else {
          src = "function " + src;
        }
      }
      const initJson = (initData === undefined) ? null : JSON.stringify(initData);
      return __threadsNative.startSource(src, initJson);
    },
    setShared: function (key, value) {
      if (typeof __threadsNative === "undefined") return;
      const k = String(key ?? "");
      if (!k) return;
      if (value === undefined) {
        __threadsNative.setSharedRaw(k, null);
      } else {
        __threadsNative.setSharedRaw(k, JSON.stringify(value));
      }
    },
    getShared: function (key, defaultValue) {
      if (typeof __threadsNative === "undefined") return defaultValue;
      const raw = __threadsNative.getSharedRaw(String(key ?? ""));
      if (raw === null || raw === undefined) return defaultValue;
      try {
        return JSON.parse(raw);
      } catch (_) {
        return raw;
      }
    },
    clearShared: function () {
      if (typeof __threadsNative !== "undefined") __threadsNative.clearShared();
    },
    stopAll: function () {
      if (typeof __threadsNative !== "undefined") __threadsNative.stopAll();
    }
  };

  function retry(times, intervalMs, fn) {
    const max = Math.max(1, Number(times || 3));
    const gap = Math.max(50, Number(intervalMs || 800));
    for (let i = 1; i <= max && !isStopped(); i++) {
      try {
        const r = fn(i);
        if (r) return r;
      } catch (e) {
        if (isStopped() || String(e).indexOf("__IAUTOJS_CANCELLED__") !== -1) {
          throw e;
        }
        if (i === max) throw e;
      }
      if (i < max && !isStopped()) sleep(gap);
    }
    return false;
  }

  function defineConfig(defaults, namespace) {
    const key = "cfg." + (namespace || "default");
    const savedRaw = storage.get(key);
    let saved = {};
    if (savedRaw) {
      if (typeof savedRaw === "object") {
        saved = savedRaw;
      } else {
        try { saved = JSON.parse(String(savedRaw)) || {}; } catch (_) {}
      }
    }
    const pkgCfg = (typeof __getUIConfig === "function") ? (__getUIConfig() || {}) : {};
    const cloudOverride = (typeof __cloudGetConfig === "function") ? (__cloudGetConfig() || {}) : {};
    return Object.assign({}, defaults || {}, saved, pkgCfg, cloudOverride);
  }

  function saveConfig(values, namespace) {
    const key = "cfg." + (namespace || "default");
    storage.set(key, values || {});
  }

  function __resolveCloudHttpTarget(serverOverride) {
    const info = (typeof __cloudConnectionInfo === "function") ? (__cloudConnectionInfo() || {}) : {};
    let base = String(serverOverride || info.httpBaseURL || "").trim().replace(/\/+$/, "");
    if (base.indexOf("ws://") === 0) base = "http://" + base.slice(5);
    else if (base.indexOf("wss://") === 0) base = "https://" + base.slice(6);
    base = base.replace(/\/ws(\/.*)?$/, "");
    const headers = {};
    if (info.token) {
      headers["X-IAuto-Token"] = String(info.token);
      headers["Authorization"] = "Bearer " + String(info.token);
    }
    return {
      base: base,
      headers: headers,
      deviceId: String(info.deviceId || ""),
      alias: String(info.alias || "")
    };
  }

  let __lastPoppedCloudPool = "";
  const cloud = {
    config: function () { return (typeof __cloudGetConfig === "function") ? (__cloudGetConfig() || {}) : {}; },
    report: function (eventName, payload) {
      return (typeof __cloudReport === "function") ? __cloudReport(String(eventName || "custom"), payload || {}) : false;
    },
    requestHuman: function (reason, timeoutMs) {
      const msg = (typeof reason === "object" && reason !== null) ? String(reason.reason || "Human verification needed") : String(reason || "Human verification needed");
      const ms = (typeof reason === "object" && reason !== null && reason.timeoutMs) ? Number(reason.timeoutMs) : (timeoutMs || 300000);
      return (typeof __requestHuman === "function") ? __requestHuman(msg, ms) : false;
    },
    /**
     * 从 :9100 云控服务器中央共享号池/任务池原子领取 1 条数据（多机并发 100% 零撞号，池空返回 null）
     */
    popTask: function (poolName, serverUrl) {
      const pool = String(poolName || "default").trim();
      const ctx = __resolveCloudHttpTarget(serverUrl);
      if (!ctx.base) return null;
      const resp = http.postJSON(ctx.base + "/api/pool/pop", {
        pool: pool,
        deviceId: ctx.deviceId,
        alias: ctx.alias
      }, ctx.headers, 8000);
      if (!resp || !resp.ok || !resp.body) return null;
      try {
        const parsed = JSON.parse(resp.body);
        if (parsed && parsed.ok && parsed.item !== undefined && parsed.item !== null) {
          __lastPoppedCloudPool = pool;
          return parsed.item;
        }
        return null;
      } catch (_) {
        return null;
      }
    },
    /**
     * 向 :9100 云控服务器中央结果池提交 1 条采集线索或养号战报（自动透传 sourcePool 注销原号池租约）
     */
    pushResult: function (poolName, rowData, serverUrl, sourcePool) {
      const pool = String(poolName || "results").trim();
      const ctx = __resolveCloudHttpTarget(serverUrl);
      if (!ctx.base) return false;
      const resolvedSourcePool = String(
        sourcePool !== undefined && sourcePool !== null && String(sourcePool).trim() !== ""
          ? sourcePool
          : __lastPoppedCloudPool
      ).trim();
      const payload = {
        pool: pool,
        deviceId: ctx.deviceId,
        alias: ctx.alias,
        data: rowData
      };
      if (resolvedSourcePool) {
        payload.sourcePool = resolvedSourcePool;
      }
      const resp = http.postJSON(ctx.base + "/api/pool/push", payload, ctx.headers, 8000);
      if (!resp || !resp.ok || !resp.body) return false;
      try {
        const parsed = JSON.parse(resp.body);
        if (parsed && parsed.ok) {
          if (resolvedSourcePool && resolvedSourcePool === __lastPoppedCloudPool) {
            __lastPoppedCloudPool = "";
          }
          return true;
        }
        return false;
      } catch (_) {
        return false;
      }
    }
  };
  function requestHuman(reason, timeoutMs) { return cloud.requestHuman(reason, timeoutMs); }
  function reportCloud(eventName, payload) { return cloud.report(eventName, payload); }
  function popCloudTask(poolName, serverUrl) { return cloud.popTask(poolName, serverUrl); }
  function pushCloudResult(poolName, rowData, serverUrl) { return cloud.pushResult(poolName, rowData, serverUrl); }

  // =========================================================================
  // 8.5 Multi-Channel Notification & Alert Webhook Suite (`notify.*`)
  // =========================================================================
  const notify = {
    webhook: function (url, payload, headers, timeoutMs) {
      if (!url) return false;
      const resp = http.postJSON(String(url), payload || {}, headers || {}, timeoutMs || 8000);
      return Boolean(resp && resp.ok);
    },
    /** iOS Bark 秒级推送：支持传纯 DeviceKey 或完整自建 Bark 服务器地址 */
    bark: function (keyOrUrl, titleOrBody, maybeBody, options) {
      const raw = String(keyOrUrl || "").trim();
      if (!raw) return false;
      const endpoint = /^https?:\/\//i.test(raw) ? raw.replace(/\/+$/, "") : ("https://api.day.app/" + encodeURIComponent(raw));
      const isOptsObj = (typeof maybeBody === "object" && maybeBody !== null);
      const hasTwo = (maybeBody !== undefined && maybeBody !== null && !isOptsObj);
      const title = hasTwo ? String(titleOrBody ?? "iAutoJS") : "iAutoJS 战报";
      const body = hasTwo ? String(maybeBody) : String(titleOrBody ?? "");
      const opts = isOptsObj ? maybeBody : (options || {});
      const payload = Object.assign({
        title: title,
        body: body,
        group: opts.group || "iAutoJS"
      }, opts);
      const resp = http.postJSON(endpoint, payload, {}, 8000);
      if (!resp || !resp.ok) return false;
      try {
        const j = JSON.parse(resp.body || "{}");
        return j.code === undefined || j.code === 200 || j.code === 0;
      } catch (_) { return true; }
    },
    /** 飞书自定义群机器人推送（校验 JSON 业务码防 HTTP 200 假成功） */
    feishu: function (webhookUrl, titleOrText, maybeText) {
      if (!webhookUrl) return false;
      const text = (maybeText === undefined)
        ? String(titleOrText ?? "")
        : (`【${titleOrText}】\n${maybeText}`);
      const resp = http.postJSON(String(webhookUrl), {
        msg_type: "text",
        content: { text: text }
      }, {}, 8000);
      if (!resp || !resp.ok) return false;
      try {
        const j = JSON.parse(resp.body || "{}");
        if (j.code !== undefined) return Number(j.code) === 0;
        if (j.StatusCode !== undefined) return Number(j.StatusCode) === 0;
        return true;
      } catch (_) { return false; }
    },
    /** 钉钉自定义群机器人推送（校验 JSON errcode） */
    dingtalk: function (webhookUrl, text) {
      if (!webhookUrl) return false;
      const resp = http.postJSON(String(webhookUrl), {
        msgtype: "text",
        text: { content: String(text ?? "") }
      }, {}, 8000);
      if (!resp || !resp.ok) return false;
      try {
        const j = JSON.parse(resp.body || "{}");
        return j.errcode === undefined || Number(j.errcode) === 0;
      } catch (_) { return false; }
    },
    /** 企业微信自定义群机器人推送（校验 JSON errcode） */
    wecom: function (webhookUrl, text) {
      if (!webhookUrl) return false;
      const resp = http.postJSON(String(webhookUrl), {
        msgtype: "text",
        text: { content: String(text ?? "") }
      }, {}, 8000);
      if (!resp || !resp.ok) return false;
      try {
        const j = JSON.parse(resp.body || "{}");
        return j.errcode === undefined || Number(j.errcode) === 0;
      } catch (_) { return false; }
    },
    /** Telegram 机器人消息推送 */
    telegram: function (botToken, chatId, text) {
      const tk = String(botToken || "").trim();
      if (!tk || !chatId) return false;
      const url = "https://api.telegram.org/bot" + tk + "/sendMessage";
      const resp = http.postJSON(url, {
        chat_id: String(chatId),
        text: String(text ?? "")
      }, {}, 10000);
      return Boolean(resp && resp.ok);
    }
  };

  function runFlow(rules, options) {
    const opts = Object.assign({ maxSteps: 500, intervalMs: 600, stuckTimeoutMs: 45000, onStuck: null }, options || {});
    let lastMatchAt = Date.now();

    for (let step = 1; step <= opts.maxSteps && !isStopped(); step++) {
      let matched = false;
      for (let i = 0; i < rules.length; i++) {
        const rule = rules[i];
        const hit = (typeof rule.when === "function") ? rule.when() : exists(rule.when);
        if (hit) {
          matched = true;
          lastMatchAt = Date.now();
          if (rule.name) pip.setStatus(`Flow: ${rule.name}`);
          const res = rule.action(hit, step);
          if (res === "DONE") return true;
          if (res === "STOP") return false;
          break;
        }
      }

      if (!matched && (Date.now() - lastMatchAt) >= opts.stuckTimeoutMs) {
        log(`[runFlow] Stuck for >${opts.stuckTimeoutMs}ms, triggering recovery...`);
        lastMatchAt = Date.now();
        if (typeof opts.onStuck === "function") {
          if (opts.onStuck() === "STOP") return false;
        }
      }
      sleep(opts.intervalMs);
    }
    return false;
  }

  // =========================================================================
  // 9. Auto Popup Guard & TikTok High-Level Suite
  // =========================================================================
  function autoDismiss(words) {
    const list = Array.isArray(words) ? words : [String(words)];
    list.forEach(function (w, idx) {
      const kw = String(w).trim();
      if (!kw) return;
      // 短英文词 (<=4 字母，如 OK/Skip) 使用精确匹配或独立词边界，彻底杜绝 textContains("OK") 误点 BOOKMARK/TIKTOK
      const isShortAscii = /^[A-Za-z]{1,4}$/.test(kw);
      const sel = isShortAscii
        ? node().type("Button").textMatches("^\\s*" + kw.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "\\s*$")
        : node().type("Button").textContains(kw);
      watcher.register("dismiss_" + idx + "_" + kw, sel, function (btn) {
        log("[AutoDismiss] Clicked popup:", btn.text);
        tapRectHuman(btn.bounds, 2);
      });
    });
  }

  function tryTikTokSchemes(paths, fallbackHttps, waitMs) {
    const w = waitMs ?? 2200;
    for (let i = 0; i < paths.length; i++) {
      if (app.openURL(paths[i])) {
        sleep(w);
        return true;
      }
    }
    return fallbackHttps ? openLink(fallbackHttps, w) : false;
  }

  const tiktok = {
    open: function (waitMs) { return openApp("tiktok", waitMs ?? 3000); },
    kill: function () { return killApp("tiktok"); },
    restart: function (waitMs) { return restartApp("tiktok", waitMs ?? 3500); },
    next: nextVideo,
    prev: prevVideo,
    like: function () { return doubleTap(); },
    watch: function (minSec, maxSec) {
      const loMs = Number(minSec ?? 5) * 1000;
      if (maxSec === undefined) {
        sleepRandom(loMs);
      } else {
        sleepRandom(loMs, Number(maxSec) * 1000);
      }
    },
    openProfile: function (username) {
      const clean = String(username || "").replace(/^@/, "").trim();
      if (!clean) return false;
      return openLink("https://www.tiktok.com/@" + clean, 2500);
    },
    jumpProfile: function (usernameOrUid) {
      const clean = String(usernameOrUid || "").replace(/^@/, "").trim();
      if (!clean) return false;
      if (/^\d{8,}$/.test(clean)) {
        return tryTikTokSchemes(
          ["snssdk1233://user/profile/" + clean, "snssdk1180://user/profile/" + clean],
          "https://www.tiktok.com/@" + clean,
          2200
        );
      }
      return openLink("https://www.tiktok.com/@" + clean, 2500);
    },
    jumpVideo: function (videoId) {
      const id = String(videoId || "").trim();
      if (!id) return false;
      return tryTikTokSchemes(
        ["snssdk1233://aweme/detail/" + id, "snssdk1180://aweme/detail/" + id],
        "https://www.tiktok.com/embed/" + id,
        2200
      );
    },
    jumpTag: function (hashtag) {
      const clean = String(hashtag || "").replace(/^#/, "").trim();
      if (!clean) return false;
      return openLink("https://www.tiktok.com/tag/" + encodeURIComponent(clean), 2500);
    },
    comment: function (templateOrText, opts) {
      const msg = spintax(templateOrText);
      const usePaste = Boolean(opts && opts.usePaste);
      if (!clickAny(["comments", "Comment", "评论", "評論"]) && !clickId("comment")) return false;
      sleepRandom(900, 1500);
      const inputField = wait("Add comment", 2500)
        || wait("添加评论", 800)
        || wait("善语结善缘", 600)
        || wait("说点什么", 600)
        || node().type("TextView").findOne(800)
        || node().type("TextField").findOne(800);
      if (!inputField) return false;
      let typedOk = false;
      if (usePaste) {
        typedOk = paste(inputField, msg);
      } else {
        typedOk = humanType(inputField, msg);
        // 仅当输入框仍为空时才回退 paste，避免分段打字半途失败叠加粘贴造成重复乱码
        if (!typedOk) {
          const curTxt = String(readText(inputField, 200) || "").trim();
          if (!curTxt) typedOk = paste(inputField, msg);
        }
      }
      if (!typedOk) return false;
      sleepRandom(450, 850);
      return Boolean(
        click({ type: "Button", text: "Post" }, 1200)
        || click({ type: "Button", text: "Send" }, 800)
        || click({ type: "Button", textContains: "发送" }, 800)
        || click({ type: "Button", textContains: "發送" }, 600)
        || click({ type: "Button", textContains: "发布" }, 600)
        || click({ type: "Button", textContains: "發布" }, 600)
        || clickId("send", 800)
      );
    },
    autoGuard: function (extraWords, opts) {
      const allowSystemAlerts = Boolean(opts && opts.allowSystemAlerts);
      const safeDefaults = ["Not Now", "Not now", "Skip", "Got it", "Later", "以后再说", "跳过", "我知道了"];
      const list = allowSystemAlerts ? safeDefaults.concat(["Allow", "OK", "允许"]) : safeDefaults;
      autoDismiss(extraWords ? list.concat(extraWords) : list);
    },
    solveCaptcha: function (sliderTarget, puzzleRegion, options) {
      return solveSlider(sliderTarget, puzzleRegion, options);
    }
  };

  function setDriverSettings(opts) {
    return (typeof __setDriverSettings === "function") ? __setDriverSettings(opts || {}) : {};
  }
  function cropImage(srcPath, x, y, w, h, savePath) {
    if (typeof srcPath === "number") {
      return images.cropImage(null, srcPath, x, y, w, h || "");
    }
    return images.cropImage(srcPath || null, x, y, w, h, savePath || "");
  }
  function multiTouch(paths, durationMs) {
    return gesture.multiTouch(paths || [], durationMs || 420);
  }
  function pinchIn(scale, opts) {
    const cfg = opts || {};
    const cx = (cfg.x !== undefined) ? Number(cfg.x) : (device.width * 0.5);
    const cy = (cfg.y !== undefined) ? Number(cfg.y) : (device.height * 0.5);
    const span = Math.max(40, Number(cfg.span || Math.min(device.width, device.height) * 0.34));
    const ratio = Math.max(0.15, Math.min(0.9, Number(scale || 0.45)));
    const halfEnd = span * ratio;
    const ms = Math.max(160, Number(cfg.durationMs || 420));
    return multiTouch([
      [[cx - span, cy - span * 0.2], [cx - halfEnd, cy - halfEnd * 0.2]],
      [[cx + span, cy + span * 0.2], [cx + halfEnd, cy + halfEnd * 0.2]]
    ], ms);
  }
  function pinchOut(scale, opts) {
    const cfg = opts || {};
    const cx = (cfg.x !== undefined) ? Number(cfg.x) : (device.width * 0.5);
    const cy = (cfg.y !== undefined) ? Number(cfg.y) : (device.height * 0.5);
    const base = Math.max(24, Number(cfg.baseSpan || Math.min(device.width, device.height) * 0.12));
    const ratio = Math.max(1.2, Math.min(3.5, Number(scale || 2.4)));
    const halfEnd = Math.min(Math.min(device.width, device.height) * 0.44, base * ratio);
    const ms = Math.max(160, Number(cfg.durationMs || 420));
    return multiTouch([
      [[cx - base, cy - base * 0.2], [cx - halfEnd, cy - halfEnd * 0.2]],
      [[cx + base, cy + base * 0.2], [cx + halfEnd, cy + halfEnd * 0.2]]
    ], ms);
  }

  const exportsMap = {
    APP_MAP, randInt, randFloat, chance, delay, sleepSec, sleepRandom, waitRandom: sleepRandom,
    timer, waitUntil, randomChoice, randomString, spintax,
    status, toast, alert, confirm, prompt, abort,
    withSnapshot, setTreeOptions, setDriverSettings, deviceHealth, freeDiskMB, getDeviceModel,
    setPowerSave, setBrightness, getBrightness, keepScreenOn, muteDevice, gc, keepAlive,
    wait, waitExact, waitId, waitAny, waitAll, waitGone, exists, existsId, countNodes, findAllTexts, readText,
    click, clickRandom, humanTap, clickExact, clickId, clickAt, clickIf, clickAny, smartClick, longClick, doubleTap,
    capturePageFingerprint, hasPageChangedSince, waitPageChange, waitPageChangeSince,
    findRightOf, findLeftOf, findBelow, findAbove, findNear,
    clickRightOf, clickLeftOf, clickBelow, clickAbove, clickNear, readBelow, readRightOf,
    swipe, humanSwipe, swipePath, dragSlider, swipeUp, swipeDown, swipeLeft, swipeRight, back,
    multiTouch, pinchIn, pinchOut,
    nextVideo, prevVideo, scrollWait, scrollClick,
    input, humanType, getClipboard, setClipboard, paste, clearInput,
    openApp, startApp, killApp, stopApp, restartApp, currentApp, currentAppInfo, clearRecentApps,
    openLink, home, lock, vibrate,
    saveToAlbum, saveImageToAlbum, saveVideoToAlbum, cleanAlbum, clearAllPhotos, modifyFileMD5,
    getVpnInfo, isVpnActive, setVpn, vpnOn, vpnOff, resetCellularIP,
    totp, totpFresh, checkIP, ensureCountry,
    setOcrLang, setOcrMode, ocrAll, ocrFind, ocrClick,
    findImage, findAllImages, existsImage, waitImage, clickImage, clickImageRandom,
    scanQRCode, generateQRCode, findSliderGap, solveSlider, screenshot, cropImage,
    getColor, matchColor, findColor, findColors, clickColor, clickColors,
    fs, require, ui, threads, retry, defineConfig, saveConfig,
    cloud, requestHuman, reportCloud, popCloudTask, pushCloudResult, notify,
    console, setTimeout, clearTimeout, setInterval, clearInterval,
    __trackTopPromise, __stepEventLoop,
    runFlow, autoDismiss, tiktok
  };

  // 将 device.width / height / scale / orientation 绑定为动态实时属性，适配横竖屏切换
  if (typeof __getDeviceMetrics === "function" && global.device && typeof Object.defineProperty === "function") {
    ["width", "height", "scale", "pixelWidth", "pixelHeight", "orientation"].forEach(function (k) {
      try {
        Object.defineProperty(global.device, k, {
          enumerable: true,
          configurable: true,
          get: function () {
            const m = __getDeviceMetrics();
            return (m && m[k] !== undefined) ? m[k] : 0;
          }
        });
      } catch (_) {}
    });
  }

  for (const name in exportsMap) {
    global[name] = exportsMap[name];
  }
})(globalThis);
"""#
}
