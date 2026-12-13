//
//  PreludeJS.swift
//  iAutoJS 纯英文极简标准库（启动脚本时 0ms 自动注入，免内存释放，内置拟人防风控与 TikTok 专属高阶封装）
//

import Foundation

enum PreludeJS {
    static let source: String = #"""
(function (global) {
  "use strict";

  // =========================================================================
  // 1. Built-in Overseas & TikTok Ecosystem App Bundle ID Registry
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

  // =========================================================================
  // 2. Human-like Anti-Detection Utilities (Randomness & Timing)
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

  function sleepRandom(minMs, maxMs) {
    const hi = (maxMs === undefined) ? Math.round(minMs * 1.35) : maxMs;
    sleep(randInt(minMs, hi));
  }

  function status(text) {
    const msg = String(text ?? "");
    pip.setStatus(msg);
    log("[Status]", msg);
  }

  // Tap inside a node's safe inner box with human-like random jitter & press duration
  function tapRectHuman(bounds, maxJitterPt) {
    if (!bounds) return false;
    const safeRx = Math.min(maxJitterPt ?? 6, Math.max(1, (bounds.width || 4) * 0.22));
    const safeRy = Math.min(maxJitterPt ?? 6, Math.max(1, (bounds.height || 4) * 0.22));
    const x = bounds.centerX + randFloat(-safeRx, safeRx);
    const y = bounds.centerY + randFloat(-safeRy, safeRy);
    return gesture.tap(x, y, randInt(36, 76));
  }

  function tapPointHuman(x, y, jitterPt) {
    const j = (jitterPt === undefined) ? 2.5 : Math.abs(jitterPt);
    const px = Math.max(1, Math.min(device.width - 1, Number(x) + randFloat(-j, j)));
    const py = Math.max(1, Math.min(device.height - 1, Number(y) + randFloat(-j, j)));
    return gesture.tap(px, py, randInt(36, 76));
  }

  // =========================================================================
  // 3. Smart Polymorphic Node Lookup & One-Liner Click APIs
  // =========================================================================
  function isNodeObject(v) {
    return v && typeof v === "object" && typeof v.click === "function" && v.bounds !== undefined;
  }

  function isSelectorObject(v) {
    return v && typeof v === "object" && typeof v.findOne === "function";
  }

  function buildSelector(target, exact) {
    if (isSelectorObject(target)) return target;
    const str = String(target ?? "");
    // Depth 22 balances full coverage with <90ms speed on iPhone 6s Plus / 7 (A9/A10)
    const sel = node().maxDepth(22);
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
      const all = node().maxDepth(20).findAll();
      for (let i = 0; i < targets.length; i++) {
        const kw = String(targets[i]);
        for (let j = 0; j < all.length; j++) {
          const n = all[j];
          if ((n.text && n.text.indexOf(kw) !== -1) || n.id === kw) {
            return kw;
          }
        }
      }
      if (Date.now() >= deadline) break;
      sleep(200);
    } while (!isStopped() && Date.now() < deadline);
    return null;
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

  function readText(target, timeoutMs) {
    const el = wait(target, (timeoutMs === undefined) ? 1500 : timeoutMs);
    return el ? (el.text || el.value || "") : "";
  }

  /**
   * Polymorphic click:
   * - click(x, y) -> human-like coordinate tap
   * - click("Follow", 3000) -> wait & tap node containing text
   * - click(node().type("Button")..., 3000) -> wait & tap selector
   * - click(nodeObj) -> tap existing node
   */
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

  function clickExact(text, timeoutMs) {
    const el = waitExact(text, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  function clickId(id, timeoutMs) {
    const el = waitId(id, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  function clickIf(target) {
    return click(target, 0);
  }

  function clickAny(targets) {
    if (!Array.isArray(targets) || targets.length === 0) return false;
    const all = node().maxDepth(20).findAll();
    for (let i = 0; i < targets.length; i++) {
      const kw = String(targets[i]);
      for (let j = 0; j < all.length; j++) {
        const n = all[j];
        if ((n.text && n.text.indexOf(kw) !== -1) || n.id === kw) {
          return tapRectHuman(n.bounds);
        }
      }
    }
    return false;
  }

  /**
   * Dual-engine smart click: Native Node Tree first (~80ms), seamless fallback to Apple Vision OCR
   */
  function smartClick(text, timeoutMs) {
    const total = (timeoutMs === undefined) ? 3000 : Math.max(0, Number(timeoutMs));
    const nodeWait = Math.min(1200, total);
    if (click(text, nodeWait)) return true;
    const remain = Math.max(0, total - nodeWait);
    return ocrClick(String(text), remain);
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

  // =========================================================================
  // 4. Resolution-Independent Swipes, TikTok Video Feed & Input
  // =========================================================================
  function swipe(x1, y1, x2, y2, durationMs) {
    return gesture.swipe(x1, y1, x2, y2, durationMs || randInt(240, 380));
  }

  function swipeUp(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.45, 0.65);
    const x2 = x1 + randFloat(-18, 18);
    const y1 = device.height * (0.5 + r / 2);
    const y2 = device.height * (0.5 - r / 2);
    return gesture.swipe(x1, y1, x2, y2, durationMs || randInt(240, 380));
  }

  function swipeDown(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.45, 0.65);
    const x2 = x1 + randFloat(-18, 18);
    const y1 = device.height * (0.5 - r / 2);
    const y2 = device.height * (0.5 + r / 2);
    return gesture.swipe(x1, y1, x2, y2, durationMs || randInt(250, 390));
  }

  function swipeLeft(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    const x1 = device.width * (0.5 + r / 2);
    const x2 = device.width * (0.5 - r / 2);
    return gesture.swipe(x1, y1, x2, y1 + randFloat(-14, 14), durationMs || randInt(220, 340));
  }

  function swipeRight(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    const x1 = device.width * (0.5 - r / 2);
    const x2 = device.width * (0.5 + r / 2);
    return gesture.swipe(x1, y1, x2, y1 + randFloat(-14, 14), durationMs || randInt(220, 340));
  }

  // iOS standard left-edge swipe-back gesture
  function back() {
    const y = device.height * randFloat(0.42, 0.62);
    return gesture.swipe(randFloat(4, 12), y, device.width * randFloat(0.62, 0.78), y + randFloat(-10, 10), randInt(220, 320));
  }

  // Natural right-thumb flick for TikTok For You feed (works across 6sP 414x736, 7 375x667, 16PM 440x956)
  function nextVideo() {
    const x1 = device.width * randFloat(0.50, 0.74);
    const y1 = device.height * randFloat(0.73, 0.83);
    const x2 = x1 + randFloat(-22, 14);
    const y2 = device.height * randFloat(0.17, 0.27);
    return gesture.swipe(x1, y1, x2, y2, randInt(195, 345));
  }

  function prevVideo() {
    const x1 = device.width * randFloat(0.48, 0.72);
    const y1 = device.height * randFloat(0.22, 0.31);
    const x2 = x1 + randFloat(-16, 18);
    const y2 = device.height * randFloat(0.74, 0.84);
    return gesture.swipe(x1, y1, x2, y2, randInt(210, 350));
  }

  function scrollClick(target, maxSwipes) {
    const limit = (maxSwipes === undefined) ? 5 : Math.max(1, Number(maxSwipes));
    for (let i = 0; i <= limit && !isStopped(); i++) {
      if (click(target, 700)) return true;
      if (i < limit) {
        swipeUp(0.48);
        sleepRandom(550, 900);
      }
    }
    return false;
  }

  /**
   * Polymorphic text input:
   * - input("hello") -> type directly into focused field
   * - input("Add comment...", "Awesome! 🔥") -> tap field first, wait keyboard, then type
   */
  function input(targetOrText, maybeText) {
    if (maybeText === undefined) {
      return gesture.inputText(String(targetOrText ?? ""));
    }
    if (!click(targetOrText, 3000)) return false;
    sleepRandom(280, 480);
    return gesture.inputText(String(maybeText ?? ""));
  }

  // =========================================================================
  // 5. App Lifecycle & System Shortcuts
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

  function killApp(nameOrBundleId) {
    const candidates = resolveBundles(nameOrBundleId);
    let anyOk = false;
    for (let i = 0; i < candidates.length; i++) {
      if (app.terminate(candidates[i])) anyOk = true;
    }
    return anyOk;
  }

  function restartApp(nameOrBundleId, waitMs) {
    killApp(nameOrBundleId);
    sleep(600);
    return openApp(nameOrBundleId, (waitMs === undefined) ? 2500 : waitMs);
  }

  function openLink(url, waitMs) {
    const ok = app.openURL(String(url));
    if (ok) sleep((waitMs === undefined) ? 1500 : Number(waitMs));
    return ok;
  }

  function home() { return gesture.pressKey("home"); }
  function lock() { return gesture.pressKey("lock"); }

  // =========================================================================
  // 6. Zero-Leak Vision OCR & Color Helpers
  // =========================================================================
  function setOcrLang(langs) { ocr.setLang(langs); }
  function ocrAll(region) { return region ? ocr.recognize(region) : ocr.recognize(); }
  function ocrFind(text, timeoutMs, region) {
    return ocr.findText(String(text), timeoutMs || 0, region);
  }
  function ocrClick(text, timeoutMs, region) {
    const item = ocr.findText(String(text), (timeoutMs === undefined) ? 3000 : timeoutMs, region);
    return item ? tapRectHuman(item.bounds) : false;
  }

  function parseOffsets(offsets) {
    if (Array.isArray(offsets)) return offsets;
    if (typeof offsets !== "string" || !offsets.trim()) return [];
    // Also supports compact "dx|dy|#RRGGBB,dx2|dy2|#RRGGBB" format
    return offsets.split(",").map(function (seg) {
      const p = seg.trim().split("|");
      return p.length >= 3 ? [Number(p[0]), Number(p[1]), p[2].split("-")[0]] : null;
    }).filter(Boolean);
  }

  function getColor(x, y) { return images.getColor(x, y); }
  function matchColor(x, y, hex, sim) { return images.matchColor(x, y, String(hex).split("-")[0], sim || 0.92); }
  function findColor(hex, region, sim) {
    const opts = { similarity: sim || 0.92 };
    if (region) opts.region = region;
    return images.findColor(String(hex).split("-")[0], opts);
  }
  function findColors(firstHex, offsets, region, sim) {
    const opts = { similarity: sim || 0.92 };
    if (region) opts.region = region;
    return images.findMultiColor(String(firstHex).split("-")[0], parseOffsets(offsets), opts);
  }
  function clickColor(hex, region, sim) {
    const pt = findColor(hex, region, sim);
    return pt ? tapPointHuman(pt.x, pt.y, 2) : false;
  }

  // =========================================================================
  // 7. Auto Popup Guard & TikTok High-Level Suite
  // =========================================================================
  function autoDismiss(words) {
    const list = Array.isArray(words) ? words : [String(words)];
    list.forEach(function (w, idx) {
      const kw = String(w).trim();
      if (!kw) return;
      watcher.register("dismiss_" + idx + "_" + kw, node().type("Button").textContains(kw), function (btn) {
        log("[AutoDismiss] Clicked popup:", btn.text);
        tapRectHuman(btn.bounds, 2);
      });
    });
  }

  const tiktok = {
    open: function (waitMs) { return openApp("tiktok", waitMs ?? 3000); },
    kill: function () { return killApp("tiktok"); },
    restart: function (waitMs) { return restartApp("tiktok", waitMs ?? 3500); },
    next: nextVideo,
    prev: prevVideo,
    like: function () { return doubleTap(); },
    watch: function (minSec, maxSec) {
      sleepRandom((minSec ?? 5) * 1000, (maxSec ?? 14) * 1000);
    },
    openProfile: function (username) {
      const clean = String(username || "").replace(/^@/, "").trim();
      if (!clean) return false;
      return openLink("https://www.tiktok.com/@" + clean, 2500);
    },
    autoGuard: function (extraWords) {
      const defaults = ["Allow", "Not Now", "Not now", "Skip", "Got it", "Later", " Agree", "OK", "允许", "以后再说", "跳过", "我知道了"];
      autoDismiss(extraWords ? defaults.concat(extraWords) : defaults);
    }
  };

  // Export all concise English globals
  const exportsMap = {
    APP_MAP, randInt, randFloat, chance, sleepRandom, waitRandom: sleepRandom,
    status, toast: status,
    wait, waitExact, waitId, waitAny, waitGone, exists, existsId, readText,
    click, clickExact, clickId, clickIf, clickAny, smartClick, longClick, doubleTap,
    swipe, swipeUp, swipeDown, swipeLeft, swipeRight, back,
    nextVideo, prevVideo, scrollClick, input,
    openApp, killApp, restartApp, openLink, home, lock,
    setOcrLang, ocrAll, ocrFind, ocrClick,
    getColor, matchColor, findColor, findColors, clickColor,
    autoDismiss, tiktok
  };

  for (const name in exportsMap) {
    global[name] = exportsMap[name];
  }
})(globalThis);
"""#
}
