//
//  PreludeJS.swift
//  iAutoJS v0.3.0 生产级全量纯英文极简标准库（0ms 自动注入，免内存释放，覆盖方位定位/剪贴板/相册/2FA/IP自检/文件队列/require/状态机/TikTok套件）
//

import Foundation

enum PreludeJS {
    static let source: String = #"""
(function (global) {
  "use strict";

  // =========================================================================
  // 1. Overseas & TikTok Ecosystem App Registry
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
  // 2. Human-like Anti-Detection, Spintax & Flow Control Utilities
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
   * Expand nested spintax template for unique comments/bios:
   * e.g. spintax("{Awesome|Great} {video|clip}! {🔥|❤️}")
   */
  function spintax(template) {
    let str = String(template ?? "");
    const rx = /\{([^{}]+)\}/g;
    let guard = 0;
    while (rx.test(str) && guard++ < 15) {
      str = str.replace(rx, function (_, group) {
        const parts = group.split("|");
        return parts[randInt(0, parts.length - 1)];
      });
    }
    return str;
  }

  function status(text) {
    const msg = String(text ?? "");
    pip.setStatus(msg);
    log("[Status]", msg);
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

  function tapPointHuman(x, y, jitterPt) {
    const j = (jitterPt === undefined) ? 2.5 : Math.abs(jitterPt);
    const px = Math.max(1, Math.min(device.width - 1, Number(x) + randFloat(-j, j)));
    const py = Math.max(1, Math.min(device.height - 1, Number(y) + randFloat(-j, j)));
    return gesture.tap(px, py, randInt(36, 76));
  }

  // =========================================================================
  // 3. Smart Polymorphic Node Lookup, Index Click & Spatial Relative Lookup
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
          if ((n.text && n.text.indexOf(kw) !== -1) || n.id === kw) return kw;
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
      const all = node().maxDepth(20).findAll();
      const allHit = targets.every(function (kw) {
        const s = String(kw);
        return all.some(function (n) { return (n.text && n.text.indexOf(s) !== -1) || n.id === s; });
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
      const t = (list[i].text || "").trim();
      if (t && out.indexOf(t) === -1) out.push(t);
    }
    return out;
  }

  function readText(target, timeoutMs) {
    const el = wait(target, (timeoutMs === undefined) ? 1500 : timeoutMs);
    return el ? (el.text || el.value || "") : "";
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

  function clickExact(text, timeoutMs) {
    const el = waitExact(text, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  function clickId(id, timeoutMs) {
    const el = waitId(id, (timeoutMs === undefined) ? 3000 : timeoutMs);
    return el ? tapRectHuman(el.bounds) : false;
  }

  /**
   * Click the N-th matching element (supports negative index like -1 for last item)
   */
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

  // --- Spatial Relative Element Lookup (rightOf / leftOf / below / above / near) ---
  function matchesRelativeFilter(candidate, filter) {
    if (!filter) return candidate.type !== "Application" && candidate.type !== "Window";
    if (isSelectorObject(filter)) return true;
    const f = String(filter);
    return candidate.type === f
      || candidate.id === f
      || (candidate.text && candidate.text.indexOf(f) !== -1);
  }

  function findRelative(anchor, direction, filter, maxDistPt) {
    const base = isNodeObject(anchor) ? anchor : wait(anchor, 2000);
    if (!base) return null;
    const ab = base.bounds;
    const pool = isSelectorObject(filter) ? filter.findAll() : node().maxDepth(24).findAll();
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

  function readBelow(anchor, filter) { const n = findBelow(anchor, filter); return n ? (n.text || n.value || "") : ""; }
  function readRightOf(anchor, filter) { const n = findRightOf(anchor, filter); return n ? (n.text || n.value || "") : ""; }

  // =========================================================================
  // 4. Swipes, TikTok Video Feed, Clipboard Paste & Input Clear
  // =========================================================================
  function swipe(x1, y1, x2, y2, durationMs) {
    return gesture.swipe(x1, y1, x2, y2, durationMs || randInt(240, 380));
  }

  function swipeUp(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.45, 0.65);
    const x2 = x1 + randFloat(-18, 18);
    return gesture.swipe(x1, device.height * (0.5 + r / 2), x2, device.height * (0.5 - r / 2), durationMs || randInt(240, 380));
  }

  function swipeDown(ratio, durationMs) {
    const r = Math.min(0.8, Math.max(0.2, Number(ratio || 0.52)));
    const x1 = device.width * randFloat(0.45, 0.65);
    const x2 = x1 + randFloat(-18, 18);
    return gesture.swipe(x1, device.height * (0.5 - r / 2), x2, device.height * (0.5 + r / 2), durationMs || randInt(250, 390));
  }

  function swipeLeft(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    return gesture.swipe(device.width * (0.5 + r / 2), y1, device.width * (0.5 - r / 2), y1 + randFloat(-14, 14), durationMs || randInt(220, 340));
  }

  function swipeRight(ratio, durationMs) {
    const r = Math.min(0.85, Math.max(0.2, Number(ratio || 0.66)));
    const y1 = device.height * randFloat(0.42, 0.58);
    return gesture.swipe(device.width * (0.5 - r / 2), y1, device.width * (0.5 + r / 2), y1 + randFloat(-14, 14), durationMs || randInt(220, 340));
  }

  function back() {
    const y = device.height * randFloat(0.42, 0.62);
    return gesture.swipe(randFloat(4, 12), y, device.width * randFloat(0.62, 0.78), y + randFloat(-10, 10), randInt(220, 320));
  }

  function nextVideo() {
    const x1 = device.width * randFloat(0.50, 0.74);
    const y1 = device.height * randFloat(0.73, 0.83);
    return gesture.swipe(x1, y1, x1 + randFloat(-22, 14), device.height * randFloat(0.17, 0.27), randInt(195, 345));
  }

  function prevVideo() {
    const x1 = device.width * randFloat(0.48, 0.72);
    const y1 = device.height * randFloat(0.22, 0.31);
    return gesture.swipe(x1, y1, x1 + randFloat(-16, 18), device.height * randFloat(0.74, 0.84), randInt(210, 350));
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

  function getClipboard() { return sys.getClipboard(); }
  function setClipboard(text) { return sys.setClipboard(String(text ?? "")); }

  /**
   * Instant clipboard paste into input field (with automatic inputText fallback)
   */
  function paste(targetOrText, maybeText) {
    let text = "";
    let field = null;
    if (maybeText === undefined) {
      text = String(targetOrText ?? "");
    } else {
      field = isNodeObject(targetOrText) ? targetOrText : wait(targetOrText, 3000);
      if (!field) return false;
      tapRectHuman(field.bounds, 2);
      sleepRandom(260, 420);
      text = String(maybeText ?? "");
    }
    setClipboard(text);
    if (field) {
      gesture.longPress(field.bounds.centerX, field.bounds.centerY, 620);
      sleepRandom(300, 480);
    }
    if (clickAny(["Paste", "粘贴"])) {
      return true;
    }
    return gesture.inputText(text);
  }

  /**
   * Clear existing text inside a TextField / SearchField
   */
  function clearInput(target) {
    if (target !== undefined) {
      const el = isNodeObject(target) ? target : wait(target, 2500);
      if (!el) return false;
      tapRectHuman(el.bounds, 2);
      sleepRandom(220, 360);
    }
    // 1. Try native iOS clear button ("Clear text" / "清除文本")
    if (clickAny(["Clear text", "清除文本"])) return true;
    // 2. Fallback: send backspaces
    return gesture.inputText("\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b\b");
  }

  // =========================================================================
  // 5. App Lifecycle, Media Album, 2FA TOTP & Proxy IP Guard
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
  function vibrate() { sys.vibrate(); }
  function saveToAlbum(source) { return sys.saveToAlbum(String(source ?? "")); }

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

  /**
   * Multi-source proxy exit IP & country check (essential before opening TikTok)
   */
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
        url: "http://ip-api.com/json",
        parse: function (j) { return { ip: j.query, country: j.countryCode, region: j.regionName || "", city: j.city || "", isp: j.isp || "" }; }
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
  // 6. Vision OCR & Color Helpers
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
  // 7. File Queue, Deduplication Set & CSV Reporting (fs.*)
  // =========================================================================
  const fs = {
    exists: function (p) { return __fsNative.exists(String(p)); },
    read: function (p) { return __fsNative.read(String(p)); },
    write: function (p, content) { return __fsNative.write(String(p), String(content ?? "")); },
    append: function (p, content) { return __fsNative.append(String(p), String(content ?? "")); },
    remove: function (p) { return __fsNative.remove(String(p)); },
    list: function (dir) { return __fsNative.list(dir ? String(dir) : ""); },

    readLines: function (p) {
      const raw = __fsNative.read(String(p));
      if (!raw) return [];
      return raw.split(/\r?\n/).map(function (s) { return s.trim(); }).filter(Boolean);
    },
    writeLines: function (p, lines) {
      const arr = Array.isArray(lines) ? lines : [];
      return __fsNative.write(String(p), arr.join("\n") + (arr.length ? "\n" : ""));
    },
    appendLine: function (p, line) {
      return __fsNative.append(String(p), String(line ?? "") + "\n");
    },
    popLine: function (p) {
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
      const cells = (Array.isArray(rowArray) ? rowArray : [rowArray]).map(function (v) {
        const s = String(v ?? "");
        return /[",\r\n]/.test(s) ? ('"' + s.replace(/"/g, '""') + '"') : s;
      });
      return __fsNative.append(String(p), cells.join(",") + "\n");
    }
  };

  // =========================================================================
  // 8. Modular require(), retry(), Anti-Stuck State Machine & Config
  // =========================================================================
  const __moduleCache = {};
  function require(moduleName) {
    const key = String(moduleName || "").trim();
    if (__moduleCache[key]) return __moduleCache[key].exports;
    const code = __fsNative.readScript(key);
    if (!code) {
      throw new Error(`Module not found: "${key}" (upload to scripts or data/modules/)`);
    }
    const mod = { exports: {} };
    __moduleCache[key] = mod;
    const wrapper = new Function("exports", "module", "require", code);
    wrapper(mod.exports, mod, require);
    return mod.exports;
  }

  function retry(times, intervalMs, fn) {
    const max = Math.max(1, Number(times || 3));
    const gap = Math.max(50, Number(intervalMs || 800));
    for (let i = 1; i <= max && !isStopped(); i++) {
      try {
        const r = fn(i);
        if (r) return r;
      } catch (e) {
        if (i === max) throw e;
      }
      if (i < max) sleep(gap);
    }
    return false;
  }

  function defineConfig(defaults, namespace) {
    const key = "cfg." + (namespace || "default");
    const savedRaw = storage.get(key);
    let saved = {};
    if (savedRaw) {
      try { saved = JSON.parse(savedRaw) || {}; } catch (_) {}
    }
    return Object.assign({}, defaults || {}, saved);
  }

  function saveConfig(values, namespace) {
    const key = "cfg." + (namespace || "default");
    storage.set(key, JSON.stringify(values || {}));
  }

  /**
   * Declarative Anti-Stuck State Machine:
   * runFlow([{ name: "feed", when: () => exists("For You"), action: () => tiktok.next() }], { maxSteps: 200, stuckTimeoutMs: 45000, onStuck: () => tiktok.restart() })
   */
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
          if (res === "DONE" || res === "STOP") return true;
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
    return true;
  }

  // =========================================================================
  // 9. Auto Popup Guard & TikTok High-Level Suite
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
    comment: function (templateOrText) {
      const msg = spintax(templateOrText);
      if (!clickAny(["comments", "Comment", "评论"]) && !clickId("comment")) return false;
      sleepRandom(900, 1500);
      if (!paste("Add comment", msg) && !input("Add comment", msg)) return false;
      sleepRandom(400, 800);
      return clickAny(["Post", "Send", "发送"]);
    },
    autoGuard: function (extraWords) {
      const defaults = ["Allow", "Not Now", "Not now", "Skip", "Got it", "Later", "OK", "允许", "以后再说", "跳过", "我知道了"];
      autoDismiss(extraWords ? defaults.concat(extraWords) : defaults);
    }
  };

  const exportsMap = {
    APP_MAP, randInt, randFloat, chance, sleepRandom, waitRandom: sleepRandom,
    randomChoice, randomString, spintax, status, toast: status, abort,
    wait, waitExact, waitId, waitAny, waitAll, waitGone, exists, existsId, countNodes, findAllTexts, readText,
    click, clickExact, clickId, clickAt, clickIf, clickAny, smartClick, longClick, doubleTap,
    findRightOf, findLeftOf, findBelow, findAbove, findNear,
    clickRightOf, clickLeftOf, clickBelow, clickAbove, clickNear, readBelow, readRightOf,
    swipe, swipeUp, swipeDown, swipeLeft, swipeRight, back,
    nextVideo, prevVideo, scrollWait, scrollClick,
    input, getClipboard, setClipboard, paste, clearInput,
    openApp, killApp, restartApp, openLink, home, lock, vibrate, saveToAlbum,
    totp, totpFresh, checkIP, ensureCountry,
    setOcrLang, ocrAll, ocrFind, ocrClick,
    getColor, matchColor, findColor, findColors, clickColor,
    fs, require, retry, defineConfig, saveConfig, runFlow,
    autoDismiss, tiktok
  };

  for (const name in exportsMap) {
    global[name] = exportsMap[name];
  }
})(globalThis);
"""#
}
