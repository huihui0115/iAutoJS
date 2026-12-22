#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v1.0.1 自建服务器参考实现（纯 Python 标准库 asyncio，零第三方依赖！单端口同时承载两项核心服务）：
1. 【按编号下载加密脚本包 HTTP 服务】
   - 将打包好的脚本文件夹放入 `server_packages/<编号_如1001>/`
   - 手机端在 iAutoJS『脚本中心』填入服务器地址 `http://<电脑或服务器IP>:9100` 并输入编号 `1001`，即可一键下载安装！
2. 【WebSocket 云控群控服务】
   - 手机端在『云控与日志』填入 `ws://<电脑或服务器IP>:9100/ws/v1/agent`
   - 支持多机在线心跳监控、实时日志回传、投屏墙，以及输入 `runpkg 1001` 一键群发命令所有手机自动下载并运行 1001 号加密脚本包！
"""

import argparse
import asyncio
import base64
import collections
import csv
import hashlib
import hmac
import io
import ipaddress
import json
import mimetypes
import os
import re
import secrets
import socket
import struct
import subprocess
import sys
import time
import urllib.parse
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PROJECT_ROOT = Path(__file__).resolve().parent.parent
PACKAGES_ROOT = PROJECT_ROOT / "server_packages"
MAX_WS_FRAME_BYTES = 16 * 1024 * 1024
WS_READ_TIMEOUT_SEC = 75.0
_ANSI_CTRL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")


def _sanitize_log_str(val: Any, max_len: int = 360) -> str:
    s = _ANSI_CTRL_RE.sub("", str(val if val is not None else ""))
    return s[:max_len]


def _verify_request_token(raw_path: str, headers: Dict[str, str], expected_token: str) -> bool:
    if not expected_token:
        return True
    provided = headers.get("x-iauto-token", "").strip()
    if not provided:
        auth = headers.get("authorization", "").strip()
        if auth.lower().startswith("bearer "):
            provided = auth[7:].strip()
    if not provided and "?" in raw_path:
        qs = urllib.parse.parse_qs(raw_path.split("?", 1)[1])
        tok_list = qs.get("token")
        if tok_list:
            provided = str(tok_list[0]).strip()
    if not provided:
        return False
    return hmac.compare_digest(provided.encode("utf-8"), expected_token.encode("utf-8"))


class ConnectedAgent:
    def __init__(self, writer: asyncio.StreamWriter, peer: str):
        self.writer = writer
        self.peer = peer
        self.device_id = ""
        self.alias = ""
        self.info: Dict[str, Any] = {}
        self.heartbeat: Dict[str, Any] = {}
        self.last_seen = time.time()
        self.latest_jpeg: bytes = b""
        self.latest_jpeg_ts: float = 0.0
        self.screen_w_pt: int = 375
        self.screen_h_pt: int = 667
        self.waiting_human: bool = False
        self.human_reason: str = ""
        self.last_eval_result: str = ""
        self.last_task_status: str = ""
        self.last_task_id: str = ""
        self.send_lock = asyncio.Lock()

    def to_summary_dict(self) -> Dict[str, Any]:
        hp = self.heartbeat.get("health") or self.info.get("health") or {}
        return {
            "deviceId": self.device_id,
            "alias": self.alias or self.device_id,
            "peer": self.peer,
            "model": hp.get("modelName") or self.info.get("machine") or self.info.get("model") or "iPhone",
            "systemVersion": self.info.get("systemVersion") or "",
            "appVersion": self.info.get("appVersion") or "1.0.1",
            "wifiIP": self.info.get("wifiIP") or "",
            "widthPt": int(self.screen_w_pt or self.info.get("widthPt") or 375),
            "heightPt": int(self.screen_h_pt or self.info.get("heightPt") or 667),
            "driverActive": bool(self.heartbeat.get("driverActive", self.info.get("driverActive", False))),
            "jsRunning": bool(self.heartbeat.get("jsRunning", self.info.get("jsRunning", False))),
            "activeScript": str(self.heartbeat.get("activeScript") or ""),
            "foregroundApp": str(self.heartbeat.get("foregroundApp") or ""),
            "waitingHuman": bool(self.waiting_human),
            "humanReason": self.human_reason,
            "lastEvalResult": self.last_eval_result,
            "lastTaskId": self.last_task_id,
            "lastTaskStatus": self.last_task_status,
            "health": hp,
            "hasFrame": len(self.latest_jpeg) > 0,
            "lastFrameTs": int(self.latest_jpeg_ts * 1000),
            "lastSeen": int(self.last_seen * 1000),
        }

    async def send_frame_locked(self, opcode: int, payload: bytes) -> None:
        async with self.send_lock:
            await ws_send_frame(self.writer, opcode=opcode, payload=payload)

    async def send_json(self, msg_type: str, payload: Dict[str, Any], msg_id: Optional[str] = None) -> None:
        env = {
            "v": 1,
            "id": msg_id or str(uuid.uuid4()),
            "type": msg_type,
            "ts": int(time.time() * 1000),
            "payload": payload,
        }
        raw = json.dumps(env, ensure_ascii=False).encode("utf-8")
        await self.send_frame_locked(opcode=0x1, payload=raw)


AGENTS: Dict[str, ConnectedAgent] = {}
GLOBAL_LOGS: "collections.deque[Dict[str, Any]]" = collections.deque(maxlen=400)
DATA_STORE_LOCK = asyncio.Lock()
_SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,48}$")
_LICENSE_RATE_BUCKETS: Dict[str, list[float]] = {}
POOL_LEASE_TIMEOUT_SEC = 1800  # 号池租约 30 分钟超时自动回收，防止手机掉线丢号


def _derive_license_ticket_mac_key() -> bytes:
    mask = [
        0x5A, 0xA5, 0x3C, 0xC3, 0x7E, 0x81, 0x19, 0xE6,
        0x4B, 0xB4, 0x2D, 0xD2, 0x6F, 0x90, 0x08, 0xF7,
    ]
    obf = [
        0x13, 0xE4, 0x69, 0x97, 0x31, 0xDE, 0x53, 0xB5,
        0x14, 0xE4, 0x66, 0x95, 0x30, 0xC6, 0x3A, 0xA8,
        0x1B, 0xE0, 0x7D, 0x87, 0x21, 0xB3, 0x29, 0xD4,
        0x7D, 0xEB, 0x60, 0x93, 0x2C, 0xCF, 0x43, 0xC6,
    ]
    root = bytes(obf[i] ^ mask[i & 15] for i in range(len(obf)))
    return hashlib.sha256(root + b":IAUTO_LICENSE_TICKET_V1").digest()


def compute_license_ticket_sig(
    code: str,
    license_key: str,
    device_id: str,
    expires_at_ts: int,
    grace_until_ts: int,
    plan_name: str,
) -> str:
    canonical = f"{code}|{license_key}|{device_id}|{expires_at_ts}|{grace_until_ts}|{plan_name}".encode("utf-8")
    return hmac.new(_derive_license_ticket_mac_key(), canonical, hashlib.sha256).hexdigest()


def _sanitize_pool_name(raw: Any, default_name: str = "default") -> str:
    s = str(raw or "").strip()
    return s if _SAFE_NAME_RE.match(s) else default_name


def _private_data_dir(packages_dir: Path) -> Path:
    """将卡密库与中央号池隔离存放在 packages_dir 同级的 server_data/ 下，杜绝经由 /packages/ 静态下载路由外泄！"""
    d = packages_dir.resolve().parent / "server_data"
    d.mkdir(parents=True, exist_ok=True)
    return d


def _atomic_write_json(path: Path, data: Any) -> None:
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def _escape_csv_formula(val: Any) -> Any:
    """防御 Excel/WPS CSV 公式注入（对 = / + / - / @ / \\t / \\r 开头的值前置单引号）"""
    if isinstance(val, str) and val and val[0] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + val
    return val


def _check_license_rate_limit(client_ip: str, limit: int = 20, window_sec: float = 60.0) -> bool:
    now = time.time()
    bucket = [t for t in _LICENSE_RATE_BUCKETS.get(client_ip, []) if now - t < window_sec]
    if len(bucket) >= limit:
        _LICENSE_RATE_BUCKETS[client_ip] = bucket
        return False
    bucket.append(now)
    _LICENSE_RATE_BUCKETS[client_ip] = bucket
    if len(_LICENSE_RATE_BUCKETS) > 1024:
        stale = [k for k, v in _LICENSE_RATE_BUCKETS.items() if not v or now - v[-1] > window_sec]
        for k in stale[:512]:
            _LICENSE_RATE_BUCKETS.pop(k, None)
    return True


def _licenses_file(packages_dir: Path) -> Path:
    target = _private_data_dir(packages_dir) / "licenses.json"
    legacy = packages_dir / "licenses.json"
    if not target.is_file() and legacy.is_file():
        try:
            target.write_bytes(legacy.read_bytes())
            legacy.rename(legacy.with_suffix(".json.migrated"))
        except Exception:
            pass
    return target


def _load_licenses(packages_dir: Path) -> Dict[str, Dict[str, Any]]:
    fp = _licenses_file(packages_dir)
    if not fp.is_file():
        return {}
    try:
        obj = json.loads(fp.read_text(encoding="utf-8-sig"))
        return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


def _save_licenses(packages_dir: Path, data: Dict[str, Dict[str, Any]]) -> None:
    _atomic_write_json(_licenses_file(packages_dir), data)


def _pools_dir(packages_dir: Path) -> Path:
    d = _private_data_dir(packages_dir) / "pools"
    d.mkdir(parents=True, exist_ok=True)
    legacy = packages_dir / "pools"
    if legacy.is_dir():
        try:
            for item in list(legacy.iterdir()):
                if item.is_file():
                    dst = d / item.name
                    if not dst.exists():
                        item.rename(dst)
        except Exception:
            pass
    return d


def _load_pool_leases(pdir: Path, pool_name: str) -> list[Dict[str, Any]]:
    lfile = pdir / f"{pool_name}.leases.json"
    if not lfile.is_file():
        return []
    try:
        arr = json.loads(lfile.read_text(encoding="utf-8"))
        return arr if isinstance(arr, list) else []
    except Exception:
        return []


def _reclaim_expired_leases(pdir: Path, pool_name: str) -> int:
    """回收超过 30 分钟未完成的租约条目回队列，防手机掉线丢号"""
    lfile = pdir / f"{pool_name}.leases.json"
    qfile = pdir / f"{pool_name}.queue.json"
    leases = _load_pool_leases(pdir, pool_name)
    if not leases:
        return 0
    now_ts = int(time.time())
    alive = []
    reclaimed = []
    for entry in leases:
        if now_ts - int(entry.get("leasedAtTs") or 0) >= POOL_LEASE_TIMEOUT_SEC:
            reclaimed.append(entry.get("item"))
        else:
            alive.append(entry)
    if not reclaimed:
        return 0
    arr: list[Any] = []
    if qfile.is_file():
        try:
            loaded = json.loads(qfile.read_text(encoding="utf-8"))
            if isinstance(loaded, list):
                arr = loaded
        except Exception:
            arr = []
    arr.extend(reclaimed)
    _atomic_write_json(qfile, arr)
    _atomic_write_json(lfile, alive)
    return len(reclaimed)


def _list_pools_summary(packages_dir: Path) -> Dict[str, Any]:
    pdir = _pools_dir(packages_dir)
    queues = []
    results = []
    for f in sorted(pdir.glob("*.queue.json")):
        name = f.name[: -len(".queue.json")]
        try:
            arr = json.loads(f.read_text(encoding="utf-8"))
            cnt = len(arr) if isinstance(arr, list) else 0
        except Exception:
            cnt = 0
        queues.append({"name": name, "remaining": cnt})
    for f in sorted(pdir.glob("*.results.jsonl")):
        name = f.name[: -len(".results.jsonl")]
        try:
            cnt = sum(1 for line in f.read_text(encoding="utf-8").splitlines() if line.strip())
        except Exception:
            cnt = 0
        results.append({"name": name, "count": cnt})
    return {"queues": queues, "results": results}


def _push_global_log(device_id: str, alias: str, level: str, ts: str, msg: str) -> None:
    GLOBAL_LOGS.append({
        "deviceId": device_id,
        "alias": alias,
        "level": level,
        "ts": ts or time.strftime("%H:%M:%S"),
        "msg": msg,
    })


async def ws_read_frame(
    reader: asyncio.StreamReader,
    max_frame_bytes: int = MAX_WS_FRAME_BYTES,
    timeout_sec: float = WS_READ_TIMEOUT_SEC,
) -> Optional[tuple[bool, int, bytes]]:
    hdr = await asyncio.wait_for(reader.readexactly(2), timeout=timeout_sec)
    b1, b2 = hdr[0], hdr[1]
    fin = (b1 & 0x80) != 0
    opcode = b1 & 0x0F
    masked = (b2 & 0x80) != 0
    length = b2 & 0x7F
    if length == 126:
        length = struct.unpack("!H", await asyncio.wait_for(reader.readexactly(2), timeout=10.0))[0]
    elif length == 127:
        length = struct.unpack("!Q", await asyncio.wait_for(reader.readexactly(8), timeout=10.0))[0]
    if length > max_frame_bytes:
        raise ValueError(f"WebSocket 帧长度超出安全上限 ({length} > {max_frame_bytes})")
    mask_key = await asyncio.wait_for(reader.readexactly(4), timeout=10.0) if masked else b""
    data = bytearray(await asyncio.wait_for(reader.readexactly(length), timeout=30.0))
    if masked:
        for i in range(length):
            data[i] ^= mask_key[i & 3]
    return fin, opcode, bytes(data)


async def ws_send_frame(writer: asyncio.StreamWriter, opcode: int, payload: bytes) -> None:
    first = 0x80 | (opcode & 0x0F)
    n = len(payload)
    if n < 126:
        header = struct.pack("!BB", first, n)
    elif n < 65536:
        header = struct.pack("!BBH", first, 126, n)
    else:
        header = struct.pack("!BBQ", first, 127, n)
    writer.write(header + payload)
    await writer.drain()


async def send_http_response(
    writer: asyncio.StreamWriter,
    status: str,
    content_type: str,
    body: bytes,
    extra_headers: str = "",
) -> None:
    hdr = (
        f"HTTP/1.1 {status}\r\n"
        f"Content-Type: {content_type}\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        "X-Content-Type-Options: nosniff\r\n"
        f"{extra_headers}"
        "Connection: close\r\n\r\n"
    ).encode("utf-8")
    writer.write(hdr + body)
    await writer.drain()
    writer.close()
    try:
        await writer.wait_closed()
    except Exception:
        pass


def list_hosted_packages(packages_dir: Path) -> list[Dict[str, Any]]:
    packages_dir.mkdir(parents=True, exist_ok=True)
    items = []
    for sub in sorted(packages_dir.iterdir()):
        mf = sub / "manifest.json"
        if sub.is_dir() and mf.is_file():
            try:
                items.append(json.loads(mf.read_text(encoding="utf-8-sig")))
            except Exception:
                pass
    return items


def _is_same_origin_post(headers: Dict[str, str]) -> bool:
    origin = headers.get("origin", "").strip()
    if not origin:
        return True
    host_hdr = headers.get("host", "").strip().split(":", 1)[0].strip("[]").lower()
    try:
        parsed = urllib.parse.urlparse(origin)
        orig_host = (parsed.hostname or "").strip("[]").lower()
        return bool(orig_host and host_hdr and orig_host == host_hdr)
    except Exception:
        return False


_PLACEHOLDER_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="568" viewBox="0 0 320 568">'
    '<rect width="320" height="568" fill="#0d1117"/>'
    '<text x="160" y="274" fill="#8b949e" font-family="sans-serif" font-size="14" text-anchor="middle">暂未开启实时投屏</text>'
    '<text x="160" y="298" fill="#58a6ff" font-family="sans-serif" font-size="12" text-anchor="middle">点击卡片或开启投屏墙即可查看</text>'
    '</svg>'
).encode("utf-8")

ADMIN_DASHBOARD_HTML = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>iAutoJS v1.0.1 云控群控矩阵 · 中央号池 · 商业卡密发卡中心</title>
<style>
  :root { --bg:#0b0f17; --panel:#141b26; --card:#192231; --bd:#283448; --txt:#e6edf3; --sub:#8b949e; --pri:#2f81f7; --ok:#2ea043; --warn:#d29922; --err:#f85149; }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--txt); font:13px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; }
  header { display:flex; align-items:center; justify-content:space-between; padding:10px 18px; background:var(--panel); border-bottom:1px solid var(--bd); flex-wrap:wrap; gap:10px; }
  .brand { font-size:16px; font-weight:700; display:flex; align-items:center; gap:10px; }
  .pill { padding:2px 9px; border-radius:99px; font-size:11.5px; background:#212c3d; color:var(--sub); border:1px solid var(--bd); }
  .pill.ok { background:rgba(46,160,67,0.16); color:#56d364; border-color:rgba(46,160,67,0.4); }
  .pill.warn { background:rgba(248,81,73,0.18); color:#ff7b72; border-color:rgba(248,81,73,0.5); animation:pulse 1.4s infinite; }
  @keyframes pulse { 0%,100%{opacity:1;} 50%{opacity:0.55;} }
  button, select, input, textarea { background:#212c3d; color:var(--txt); border:1px solid var(--bd); border-radius:6px; padding:6px 11px; font-size:12.5px; outline:none; font-family:inherit; }
  button { cursor:pointer; font-weight:600; transition:0.15s; }
  button:hover { filter:brightness(1.12); }
  button.pri { background:var(--pri); border-color:var(--pri); color:#fff; }
  button.ok { background:var(--ok); border-color:var(--ok); color:#fff; }
  button.err { background:var(--err); border-color:var(--err); color:#fff; }
  .nav-tabs { display:flex; gap:6px; }
  .nav-tab { background:#182130; border:1px solid var(--bd); color:var(--sub); padding:5px 12px; border-radius:7px; }
  .nav-tab.act { background:var(--pri); border-color:var(--pri); color:#fff; }
  .panel-box { margin:16px 18px; background:var(--panel); border:1px solid var(--bd); border-radius:10px; padding:16px; }
  table.adm-tbl { width:100%; border-collapse:collapse; font-size:12px; margin-top:10px; }
  .adm-tbl th, .adm-tbl td { border-bottom:1px solid var(--bd); padding:8px 10px; text-align:left; }
  .adm-tbl th { color:var(--sub); background:rgba(0,0,0,0.2); }
  .toolbar { display:flex; align-items:center; gap:8px; padding:10px 18px; background:#101620; border-bottom:1px solid var(--bd); flex-wrap:wrap; }
  .alert-bar { display:none; align-items:center; justify-content:space-between; padding:9px 18px; background:rgba(248,81,73,0.16); border-bottom:1px solid var(--err); color:#ffa198; font-weight:600; }
  .grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(235px, 1fr)); gap:14px; padding:16px 18px; }
  .dev-card { background:var(--card); border:1px solid var(--bd); border-radius:10px; overflow:hidden; display:flex; flex-direction:column; transition:0.18s; }
  .dev-card.human { border-color:var(--err); box-shadow:0 0 0 2px rgba(248,81,73,0.35); }
  .dev-hd { padding:8px 10px; display:flex; align-items:center; justify-content:space-between; border-bottom:1px solid var(--bd); background:rgba(0,0,0,0.18); }
  .screen-wrap { position:relative; width:100%; aspect-ratio:9/16; background:#090c10; cursor:pointer; display:flex; align-items:center; justify-content:center; overflow:hidden; }
  .screen-wrap img { width:100%; height:100%; object-fit:contain; display:block; }
  .human-tag { position:absolute; inset:auto 8px 8px 8px; background:rgba(248,81,73,0.94); color:#fff; padding:6px 8px; border-radius:6px; font-size:11.5px; font-weight:700; text-align:center; }
  .dev-meta { padding:8px 10px; font-size:11.5px; color:var(--sub); display:flex; flex-direction:column; gap:4px; }
  .dev-ft { padding:7px 10px; border-top:1px solid var(--bd); display:flex; gap:6px; }
  .dev-ft button { flex:1; padding:4px 6px; font-size:11.5px; }
  .log-dock { margin:0 18px 18px; background:var(--panel); border:1px solid var(--bd); border-radius:10px; overflow:hidden; }
  .log-hd { padding:7px 12px; border-bottom:1px solid var(--bd); display:flex; justify-content:space-between; align-items:center; font-weight:600; }
  #logStream { height:170px; overflow-y:auto; padding:8px 12px; font:11.5px/1.5 Consolas,monospace; color:#c9d1d9; }
  .modal-mask { position:fixed; inset:0; background:rgba(0,0,0,0.75); display:none; align-items:center; justify-content:center; z-index:99; padding:16px; }
  .modal { background:var(--panel); border:1px solid var(--bd); border-radius:12px; max-width:760px; width:100%; display:grid; grid-template-columns:340px 1fr; overflow:hidden; max-height:92vh; }
  @media (max-width:720px) { .modal { grid-template-columns:1fr; overflow-y:auto; } }
  .remote-stage { background:#05070a; display:flex; align-items:center; justify-content:center; padding:10px; user-select:none; }
  .remote-stage img { max-width:100%; max-height:76vh; border-radius:8px; border:1px solid var(--bd); cursor:crosshair; -webkit-user-drag:none; }
  .remote-ctrl { padding:16px; display:flex; flex-direction:column; gap:11px; overflow-y:auto; }
</style>
</head>
<body>
  <header>
    <div class="brand">
      <span>☁️ iAutoJS v1.0.1 云控矩阵</span>
      <span class="pill ok" id="statOnline">在线 0 台</span>
      <span class="pill" id="statRunning">运行中 0 台</span>
      <span class="pill" id="statPkgs">托管包 0 个</span>
    </div>
    <div class="nav-tabs">
      <button class="nav-tab act" id="tabBtnMatrix" onclick="switchView('matrix')">📱 群控投屏矩阵</button>
      <button class="nav-tab" id="tabBtnPool" onclick="switchView('pool')">🗂 中央号池 &amp; CSV 战报</button>
      <button class="nav-tab" id="tabBtnLicense" onclick="switchView('license')">🔑 商业卡密发卡中心</button>
    </div>
    <div style="display:flex;gap:8px;align-items:center;">
      <input id="inpToken" type="password" placeholder="访问 Token (未设可留空)" style="width:155px;" onchange="saveToken()" />
      <button onclick="refreshState()">🔄 刷新</button>
    </div>
  </header>

  <div class="alert-bar" id="humanAlertBar">
    <span id="humanAlertText">⚠️ 检测到设备请求人工处理滑块验证码！</span>
    <button class="err" onclick="openFirstWaitingDevice()">🖐 立即打开远程代滑放行</button>
  </div>

  <div id="viewMatrix">
  <div class="toolbar">
    <label style="display:flex;align-items:center;gap:4px;cursor:pointer;font-weight:600;">
      <input type="checkbox" id="chkSelectAll" checked onchange="toggleSelectAll(this.checked)" /> 全选设备
    </label>
    <select id="selPkg" style="min-width:190px;"><option value="">-- 选择加密脚本包 --</option></select>
    <button class="ok" onclick="batchRunSelectedPkg()">🚀 批量下发运行</button>
    <button class="err" onclick="batchStop()">⏹ 批量停止</button>
    <button class="pri" id="btnWall" onclick="toggleWallStream()">📺 开启投屏墙</button>
    <div style="display:flex;gap:5px;flex:1;min-width:240px;">
      <input id="inpBatchEval" placeholder="输入单行 JS 群发执行 (如 toast('群控测试') 或 startApp('tiktok'))" style="flex:1;" />
      <button onclick="batchEval()">⚡ 群发执行</button>
    </div>
  </div>

  <div class="grid" id="deviceGrid">
    <div style="color:var(--sub);padding:24px;">正在等待手机端『云控与日志』连接 <code>ws://&lt;本机IP&gt;:9100/ws/v1/agent</code> ...</div>
  </div>

  <div class="log-dock">
    <div class="log-hd">
      <span>📜 全网手机实时日志聚合流</span>
      <span style="font-size:11px;color:var(--sub);" id="logCountInfo">自动实时滚动</span>
    </div>
    <div id="logStream">暂无设备日志...</div>
  </div>
  </div>

  <!-- ========== 视图 2：中央共享号池原子分发 & 采集战果 CSV 汇总 ========== -->
  <div id="viewPool" style="display:none;">
    <div class="panel-box">
      <h3 style="margin:0 0 8px;">📥 批量灌入中央共享号池 / 任务队列（多台手机调用 <code>cloud.popTask("池名")</code> 自动一人领一条零撞号）</h3>
      <div style="display:flex;gap:8px;margin-bottom:8px;flex-wrap:wrap;align-items:center;">
        <label>号池名称: <input id="inpPoolName" value="tiktok_accounts" style="width:170px;font-family:monospace;" /></label>
        <label style="cursor:pointer;"><input type="checkbox" id="chkPoolDedup" checked /> 自动去重</label>
        <button class="ok" onclick="pushPoolLines()">➕ 批量导入到号池</button>
      </div>
      <textarea id="txtPoolLines" rows="5" style="width:100%;font-family:Consolas,monospace;" placeholder="每行一条账号、密码、2FA密钥或目标博主链接（也可每行写 JSON 对象，如 {&quot;user&quot;:&quot;acc1&quot;,&quot;totp&quot;:&quot;JBSW...&quot;}）"></textarea>

      <div style="display:grid;grid-template-columns:1fr 1fr;gap:16px;margin-top:16px;">
        <div>
          <strong>📦 当前待领号池列表</strong>
          <div id="poolQueueList" style="margin-top:8px;color:var(--sub);">暂无数据</div>
        </div>
        <div>
          <strong>📊 手机回传战果池列表（调用 <code>cloud.pushResult("池名", {...})</code> 自动汇总）</strong>
          <div id="poolResultList" style="margin-top:8px;color:var(--sub);">暂无回传数据</div>
        </div>
      </div>
    </div>
  </div>

  <!-- ========== 视图 3：商业卡密发卡、设备绑定与封卡中心 ========== -->
  <div id="viewLicense" style="display:none;">
    <div class="panel-box">
      <h3 style="margin:0 0 8px;">🔑 商业授权卡密在线生成与设备绑定管理（工程 <code>project.json</code> 设 <code>"requireLicense": true</code> 即可启用）</h3>
      <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin-bottom:10px;">
        <label>适用脚本编号: <input id="licPkgCode" value="*" style="width:85px;font-family:monospace;" title="* 表示通用于全部脚本包，或填如 1001" /></label>
        <label>套餐时长:
          <select id="licDays">
            <option value="1">天卡 (1天)</option>
            <option value="7">周卡 (7天)</option>
            <option value="30" selected>月卡 (30天)</option>
            <option value="90">季卡 (90天)</option>
            <option value="365">年卡 (365天)</option>
            <option value="3650">永久卡 (10年)</option>
          </select>
        </label>
        <label>最大绑定手机数: <input id="licMaxDevs" type="number" value="1" min="1" max="500" style="width:68px;" /></label>
        <label>生成张数: <input id="licCount" type="number" value="1" min="1" max="100" style="width:60px;" /></label>
        <input id="licNote" placeholder="客户备注 (可选)" style="width:140px;" />
        <button class="ok" onclick="generateLicensesNow()">⚡ 立即生成卡密</button>
      </div>
      <div id="newLicOut" style="display:none;padding:10px;background:#0d141f;border:1px solid var(--ok);border-radius:7px;font-family:Consolas,monospace;margin-bottom:10px;white-space:pre-wrap;color:#56d364;"></div>
      <table class="adm-tbl">
        <thead>
          <tr><th>卡密 (点击复制)</th><th>适用包</th><th>套餐</th><th>状态 / 到期时间 (首次激活起算)</th><th>已绑设备</th><th>备注</th><th>操作</th></tr>
        </thead>
        <tbody id="licenseTableBody"><tr><td colspan="7" style="color:var(--sub);">暂无已生成卡密</td></tr></tbody>
      </table>
    </div>
  </div>

  <!-- 单机高清远程控屏 & 人工过验证码接管台 -->
  <div class="modal-mask" id="remoteModal" onclick="if(event.target===this)closeRemoteModal()">
    <div class="modal">
      <div class="remote-stage">
        <img id="remoteImg" alt="远程实时画面" draggable="false" />
      </div>
      <div class="remote-ctrl">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <strong style="font-size:15px;" id="modalTitle">设备远程接管</strong>
          <button onclick="closeRemoteModal()">✕ 关闭</button>
        </div>
        <div id="modalHumanBox" style="display:none;padding:10px;border-radius:8px;background:rgba(248,81,73,0.14);border:1px solid var(--err);">
          <div style="color:#ffa198;font-weight:700;margin-bottom:6px;" id="modalHumanReason">等待人工过验证码</div>
          <div style="display:flex;gap:8px;">
            <button class="ok" style="flex:1;" onclick="resolveHuman(true)">✅ 已滑过验证，放行继续</button>
            <button class="err" onclick="resolveHuman(false)">✕ 拒绝/中止</button>
          </div>
        </div>
        <div style="font-size:12px;color:var(--sub);" id="modalMeta">提示：直接在左侧手机画面上点击或按住鼠标拖拽即可远程过滑块！</div>
        <div style="display:flex;gap:6px;flex-wrap:wrap;">
          <button onclick="sendModalKey('home')">🏠 Home主屏</button>
          <button onclick="sendModalKey('lock')">🔒 锁屏键</button>
          <button class="err" onclick="sendSingleCmd(activeModalDevId, 'stop', {})">⏹ 停止脚本</button>
        </div>
        <div style="display:flex;gap:6px;">
          <input id="inpModalText" placeholder="向手机当前输入框发送文字..." style="flex:1;" />
          <button class="pri" onclick="sendModalText()">发送文字</button>
        </div>
        <div style="display:flex;flex-direction:column;gap:5px;">
          <span style="font-size:12px;color:var(--sub);">单机调试 JS 表达式:</span>
          <div style="display:flex;gap:6px;">
            <input id="inpModalEval" placeholder="如 currentApp() 或 device.health()" style="flex:1;" />
            <button onclick="sendModalEval()">执行</button>
          </div>
          <pre id="modalEvalOut" style="margin:0;padding:8px;background:#0b0f17;border:1px solid var(--bd);border-radius:6px;font-size:11px;white-space:pre-wrap;min-height:42px;color:#7ee787;"></pre>
        </div>
      </div>
    </div>
  </div>

<script>
  let devices = [];
  let packages = [];
  let selectedIds = new Set();
  let initializedSelection = false;
  let wallActive = false;
  let wallLeaseTimer = null;
  let activeModalDevId = '';
  let modalFrameTimer = null;
  let modalLeaseTimer = null;
  let touchDragStart = null;

  document.getElementById('inpToken').value = localStorage.getItem('iauto_cloud_token') || '';
  function saveToken() {
    localStorage.setItem('iauto_cloud_token', document.getElementById('inpToken').value.trim());
    refreshState();
  }
  function getToken() { return (document.getElementById('inpToken').value || '').trim(); }
  function authHeaders(extra) {
    const h = Object.assign({ 'Content-Type': 'application/json' }, extra || {});
    const t = getToken();
    if (t) h['X-IAuto-Token'] = t;
    return h;
  }
  function frameUrl(devId, ts) {
    const t = getToken();
    return `/api/admin/frame/${encodeURIComponent(devId)}?t=${ts || Date.now()}${t ? '&token=' + encodeURIComponent(t) : ''}`;
  }
  function esc(s) { return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }

  async function sendCmd(deviceIds, cmd, params) {
    const r = await fetch('/api/admin/command', {
      method: 'POST',
      headers: authHeaders(),
      body: JSON.stringify(Object.assign({ deviceIds, command: cmd }, params || {}))
    });
    return r.json();
  }
  function sendSingleCmd(devId, cmd, params) { return sendCmd([devId], cmd, params).then(() => setTimeout(refreshState, 250)); }

  function getTargetIds() {
    const onlineIds = devices.map(d => d.deviceId);
    const picked = onlineIds.filter(id => selectedIds.has(id));
    if (!picked.length) {
      alert('请先勾选至少 1 台目标手机（或点击“全选”按钮），已阻止空勾选误触全场设备！');
      return [];
    }
    return picked;
  }

  function toggleSelectAll(on) {
    if (on) devices.forEach(d => selectedIds.add(d.deviceId));
    else selectedIds.clear();
    renderDevices();
  }
  function toggleDevCheck(id, on) {
    if (on) selectedIds.add(id); else selectedIds.delete(id);
  }

  async function batchRunSelectedPkg() {
    const code = document.getElementById('selPkg').value;
    if (!code) { alert('请先在下拉框选择一个加密脚本包'); return; }
    const ids = getTargetIds();
    if (!ids.length) return;
    await sendCmd(ids, 'run_package', { packageCode: code, forceUpdate: true });
    setTimeout(refreshState, 400);
  }
  async function batchStop() {
    const ids = getTargetIds();
    if (!ids.length) return;
    await sendCmd(ids, 'stop', {});
    setTimeout(refreshState, 300);
  }
  async function batchEval() {
    const code = document.getElementById('inpBatchEval').value.trim();
    if (!code) return;
    const ids = getTargetIds();
    if (!ids.length) return;
    await sendCmd(ids, 'eval', { code });
    setTimeout(refreshState, 450);
  }
  async function toggleWallStream() {
    wallActive = !wallActive;
    const btn = document.getElementById('btnWall');
    if (wallLeaseTimer) { clearInterval(wallLeaseTimer); wallLeaseTimer = null; }
    if (wallActive) {
      btn.textContent = '⏹ 关闭投屏墙';
      btn.className = 'err';
      await sendCmd('*', 'screen_start', { mode: 'wall', leaseSeconds: 75 });
      wallLeaseTimer = setInterval(() => {
        if (wallActive) sendCmd('*', 'screen_start', { mode: 'wall', leaseSeconds: 75 });
      }, 45000);
    } else {
      btn.textContent = '📺 开启投屏墙';
      btn.className = 'pri';
      await sendCmd('*', 'screen_stop', {});
    }
  }

  async function refreshState() {
    try {
      const res = await fetch('/api/admin/state', { headers: authHeaders() });
      if (res.status === 401) {
        document.getElementById('deviceGrid').innerHTML = '<div style="color:var(--err);padding:24px;">🔒 服务器已启用 Token 鉴权，请在右上角填入正确的访问 Token。</div>';
        return;
      }
      const data = await res.json();
      devices = data.devices || [];
      packages = data.packages || [];
      if (!initializedSelection && devices.length > 0) {
        devices.forEach(d => selectedIds.add(d.deviceId));
        initializedSelection = true;
      }
      document.getElementById('statOnline').textContent = `在线 ${devices.length} 台`;
      document.getElementById('statRunning').textContent = `运行中 ${devices.filter(d => d.jsRunning).length} 台`;
      document.getElementById('statPkgs').textContent = `托管包 ${packages.length} 个`;

      const sel = document.getElementById('selPkg');
      const prevVal = sel.value;
      sel.innerHTML = '<option value="">-- 选择加密脚本包 --</option>' + packages.map(p =>
        `<option value="${esc(p.code)}">#${esc(p.code)} ${esc(p.name)} (v${esc(p.version || '1.0')})</option>`
      ).join('');
      if (prevVal) sel.value = prevVal;
      else if (packages.length === 1) sel.value = packages[0].code;

      const waitingList = devices.filter(d => d.waitingHuman);
      const bar = document.getElementById('humanAlertBar');
      if (waitingList.length > 0) {
        bar.style.display = 'flex';
        document.getElementById('humanAlertText').textContent = `⚠️ 有 ${waitingList.length} 台手机正在等待人工协助过验证 (${waitingList.map(x => x.alias + ': ' + x.humanReason).join(' | ')})`;
      } else {
        bar.style.display = 'none';
      }

      renderDevices();
      renderLogs(data.logs || []);
      renderPools(data.pools || {});
      renderLicenses(data.licenses || []);
      syncActiveModal();
    } catch (_) {}
  }

  function switchView(v) {
    ['matrix','pool','license'].forEach(k => {
      const cap = k.charAt(0).toUpperCase() + k.slice(1);
      document.getElementById('view' + cap).style.display = (k === v) ? 'block' : 'none';
      document.getElementById('tabBtn' + cap).classList.toggle('act', k === v);
    });
  }

  function renderPools(pools) {
    const qList = pools.queues || [];
    const rList = pools.results || [];
    document.getElementById('poolQueueList').innerHTML = qList.length
      ? qList.map(q => `<div style="display:flex;justify-content:space-between;align-items:center;padding:6px 0;border-bottom:1px solid var(--bd);">`
          + `<span><code>${esc(q.name)}</code> · 剩余 <b>${q.remaining}</b> 条</span>`
          + `<button class="err" style="padding:2px 8px;font-size:11px;" onclick="poolAction('clear_queue','${esc(q.name)}')">清空</button></div>`).join('')
      : '暂无待领队列';
    const tok = getToken();
    document.getElementById('poolResultList').innerHTML = rList.length
      ? rList.map(r => `<div style="display:flex;justify-content:space-between;align-items:center;padding:6px 0;border-bottom:1px solid var(--bd);">`
          + `<span><code>${esc(r.name)}</code> · 已收集 <b>${r.count}</b> 条</span>`
          + `<span style="display:flex;gap:6px;">`
          + `<a href="/api/admin/pool/export?pool=${encodeURIComponent(r.name)}${tok ? '&token='+encodeURIComponent(tok) : ''}" style="color:#58a6ff;text-decoration:none;font-weight:700;">⬇ 导出 CSV</a>`
          + `<button class="err" style="padding:2px 8px;font-size:11px;" onclick="poolAction('clear_results','${esc(r.name)}')">清空</button>`
          + `</span></div>`).join('')
      : '暂无回传战果';
  }

  async function pushPoolLines() {
    const pool = document.getElementById('inpPoolName').value.trim() || 'tiktok_accounts';
    const raw = document.getElementById('txtPoolLines').value;
    const dedup = document.getElementById('chkPoolDedup').checked;
    const lines = raw.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
    if (!lines.length) { alert('请先粘贴至少一行数据'); return; }
    const res = await fetch('/api/admin/pool', {
      method: 'POST', headers: authHeaders(),
      body: JSON.stringify({ action: 'push_lines', pool, lines, dedup })
    }).then(x => x.json());
    if (res.ok) {
      document.getElementById('txtPoolLines').value = '';
      refreshState();
    }
  }

  async function poolAction(action, pool) {
    await fetch('/api/admin/pool', {
      method: 'POST', headers: authHeaders(),
      body: JSON.stringify({ action, pool })
    });
    refreshState();
  }

  function renderLicenses(list) {
    const tb = document.getElementById('licenseTableBody');
    if (!list.length) {
      tb.innerHTML = '<tr><td colspan="7" style="color:var(--sub);">暂无已生成卡密</td></tr>';
      return;
    }
    tb.innerHTML = list.map(lic => {
      const boundCnt = Object.keys(lic.boundDevices || {}).length;
      let statusHtml = '';
      if (lic.disabled) statusHtml = '<span style="color:var(--err);font-weight:700;">⛔ 已封禁</span>';
      else if (!lic.activatedAtTs) statusHtml = '<span style="color:#58a6ff;">未激活 (待首次使用起算)</span>';
      else if (lic.expired) statusHtml = `<span style="color:var(--err);">已过期 (${esc(lic.expiresAt)})</span>`;
      else statusHtml = `<span style="color:#56d364;">有效至 ${esc(lic.expiresAt)}</span>`;
      return `<tr>`
        + `<td style="font-family:Consolas,monospace;font-weight:700;cursor:pointer;color:#79c0ff;" onclick="navigator.clipboard?.writeText('${esc(lic.key)}')" title="点击复制">${esc(lic.key)}</td>`
        + `<td><code>${esc(lic.packageCode)}</code></td>`
        + `<td>${esc(lic.planName)}</td>`
        + `<td>${statusHtml}</td>`
        + `<td>${boundCnt} / ${lic.maxDevices} 台</td>`
        + `<td>${esc(lic.note || '-')}</td>`
        + `<td style="display:flex;gap:4px;">`
        + `<button style="padding:2px 7px;font-size:11px;" onclick="licAction('unbind_devices','${esc(lic.key)}')">解绑</button>`
        + `<button style="padding:2px 7px;font-size:11px;" onclick="licAction('toggle_disable','${esc(lic.key)}')">${lic.disabled ? '解封' : '封卡'}</button>`
        + `<button class="err" style="padding:2px 7px;font-size:11px;" onclick="licAction('delete','${esc(lic.key)}')">删</button>`
        + `</td></tr>`;
    }).join('');
  }

  async function generateLicensesNow() {
    const packageCode = document.getElementById('licPkgCode').value.trim() || '*';
    const sel = document.getElementById('licDays');
    const durationDays = Number(sel.value || 30);
    const planName = sel.options[sel.selectedIndex].text;
    const maxDevices = Math.max(1, Number(document.getElementById('licMaxDevs').value || 1));
    const count = Math.min(100, Math.max(1, Number(document.getElementById('licCount').value || 1)));
    const note = document.getElementById('licNote').value.trim();
    const res = await fetch('/api/admin/license', {
      method: 'POST', headers: authHeaders(),
      body: JSON.stringify({ action: 'create', packageCode, durationDays, planName, maxDevices, count, note })
    }).then(x => x.json());
    if (res.ok && res.createdKeys) {
      const out = document.getElementById('newLicOut');
      out.style.display = 'block';
      out.textContent = '✅ 新生成卡密（已可直接发给客户在手机端输入）：\n' + res.createdKeys.join('\n');
      refreshState();
    }
  }

  async function licAction(action, key) {
    await fetch('/api/admin/license', {
      method: 'POST', headers: authHeaders(),
      body: JSON.stringify({ action, key })
    });
    refreshState();
  }

  function renderDevices() {
    const grid = document.getElementById('deviceGrid');
    if (!devices.length) {
      grid.innerHTML = '<div style="color:var(--sub);padding:24px;">当前暂无手机在线。请在手机 iAutoJS『云控与日志』页填入 <code>ws://&lt;服务器IP&gt;:9100/ws/v1/agent</code> 点击连接。</div>';
      return;
    }
    grid.innerHTML = devices.map(d => {
      const hp = d.health || {};
      const checked = selectedIds.has(d.deviceId) ? 'checked' : '';
      const runBadge = d.jsRunning
        ? `<span class="pill ok">运行中 ${esc(d.activeScript)}</span>`
        : `<span class="pill">空闲</span>`;
      const bat = (hp.battery !== undefined && hp.battery >= 0) ? ` · 🔋${hp.battery}%` : '';
      return `<div class="dev-card${d.waitingHuman ? ' human' : ''}">`
        + `<div class="dev-hd">`
        + `<label style="display:flex;align-items:center;gap:6px;font-weight:700;cursor:pointer;overflow:hidden;">`
        + `<input type="checkbox" ${checked} onchange="toggleDevCheck('${esc(d.deviceId)}', this.checked)" />`
        + `<span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">${esc(d.alias)}</span></label>`
        + runBadge
        + `</div>`
        + `<div class="screen-wrap" onclick="openRemoteModal('${esc(d.deviceId)}')">`
        + `<img src="${frameUrl(d.deviceId, d.lastFrameTs || 1)}" alt="screen" />`
        + (d.waitingHuman ? `<div class="human-tag">🖐 等待人工: ${esc(d.humanReason)} (点击代滑)</div>` : '')
        + `</div>`
        + `<div class="dev-meta">`
        + `<div>📱 ${esc(d.model)} · iOS ${esc(d.systemVersion)} · ${d.widthPt}x${d.heightPt}</div>`
        + `<div>🧠 RAM ${esc(hp.footprintMB ?? '-')}MB${bat} · 🌐 ${esc(d.wifiIP)}</div>`
        + `<div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">前台: ${esc(d.foregroundApp || '-')}</div>`
        + `</div>`
        + `<div class="dev-ft">`
        + `<button class="pri" onclick="openRemoteModal('${esc(d.deviceId)}')">👆 远程控屏</button>`
        + (d.waitingHuman
            ? `<button class="ok" onclick="sendSingleCmd('${esc(d.deviceId)}','human_resume',{approved:true})">✅ 放行</button>`
            : `<button onclick="runPkgOnSingle('${esc(d.deviceId)}')">▶ 跑包</button>`)
        + `<button class="err" onclick="sendSingleCmd('${esc(d.deviceId)}','stop',{})">⏹</button>`
        + `</div>`
        + `</div>`;
    }).join('');
  }

  function runPkgOnSingle(devId) {
    const code = document.getElementById('selPkg').value;
    if (!code) { alert('请先在顶部下拉框选择要下发的脚本包'); return; }
    sendSingleCmd(devId, 'run_package', { packageCode: code, forceUpdate: true });
  }

  function renderLogs(logs) {
    const box = document.getElementById('logStream');
    if (!logs.length) return;
    const atBottom = (box.scrollHeight - box.scrollTop - box.clientHeight) < 40;
    box.innerHTML = logs.slice(-140).map(x =>
      `<div><span style="color:#58a6ff;">[${esc(x.alias)}]</span> <span style="color:#8b949e;">[${esc(x.ts)}]</span> ${esc(x.msg)}</div>`
    ).join('');
    if (atBottom) box.scrollTop = box.scrollHeight;
  }

  function openFirstWaitingDevice() {
    const hit = devices.find(d => d.waitingHuman);
    if (hit) openRemoteModal(hit.deviceId);
  }

  async function openRemoteModal(devId) {
    activeModalDevId = devId;
    document.getElementById('remoteModal').style.display = 'flex';
    syncActiveModal();
    await sendCmd([devId], 'screen_start', { mode: 'control', leaseSeconds: 60 });
    if (modalFrameTimer) clearInterval(modalFrameTimer);
    if (modalLeaseTimer) clearInterval(modalLeaseTimer);
    // 每 25 秒自动续期控屏租约，避免 1 分钟后手机自动停流
    modalLeaseTimer = setInterval(() => {
      if (activeModalDevId) {
        sendCmd([activeModalDevId], 'screen_start', { mode: 'control', leaseSeconds: 60 });
      }
    }, 25000);
    modalFrameTimer = setInterval(() => {
      if (!activeModalDevId) return;
      document.getElementById('remoteImg').src = frameUrl(activeModalDevId, Date.now());
    }, 350);
  }

  function closeRemoteModal() {
    const oldId = activeModalDevId;
    activeModalDevId = '';
    document.getElementById('remoteModal').style.display = 'none';
    if (modalFrameTimer) { clearInterval(modalFrameTimer); modalFrameTimer = null; }
    if (modalLeaseTimer) { clearInterval(modalLeaseTimer); modalLeaseTimer = null; }
    if (oldId && !wallActive) sendCmd([oldId], 'screen_stop', {});
  }

  function syncActiveModal() {
    if (!activeModalDevId) return;
    const d = devices.find(x => x.deviceId === activeModalDevId);
    if (!d) return;
    document.getElementById('modalTitle').textContent = `${d.alias} (${d.model} iOS ${d.systemVersion})`;
    document.getElementById('remoteImg').src = frameUrl(d.deviceId, d.lastFrameTs || Date.now());
    const hBox = document.getElementById('modalHumanBox');
    if (d.waitingHuman) {
      hBox.style.display = 'block';
      document.getElementById('modalHumanReason').textContent = `⚠️ 脚本挂起原因: ${d.humanReason}`;
    } else {
      hBox.style.display = 'none';
    }
    if (d.lastEvalResult) {
      document.getElementById('modalEvalOut').textContent = d.lastEvalResult;
    }
  }

  async function resolveHuman(approved) {
    if (!activeModalDevId) return;
    await sendCmd([activeModalDevId], 'human_resume', { approved });
    setTimeout(refreshState, 250);
  }
  async function sendModalKey(key) {
    if (!activeModalDevId) return;
    await sendCmd([activeModalDevId], 'touch', { action: 'key', key });
  }
  async function sendModalText() {
    const inp = document.getElementById('inpModalText');
    if (!activeModalDevId || !inp.value) return;
    await sendCmd([activeModalDevId], 'touch', { action: 'text', text: inp.value });
    inp.value = '';
  }
  async function sendModalEval() {
    const code = document.getElementById('inpModalEval').value.trim();
    if (!activeModalDevId || !code) return;
    document.getElementById('modalEvalOut').textContent = '执行中...';
    await sendCmd([activeModalDevId], 'eval', { code });
    setTimeout(refreshState, 400);
  }

  // 远程画面鼠标点选与拖拽滑块事件 (严格扣除 object-fit: contain 黑边偏移，防止非 9:16 弹窗偏位)
  const rImg = document.getElementById('remoteImg');
  function imgNormPt(e) {
    const r = rImg.getBoundingClientRect();
    let boxLeft = r.left, boxTop = r.top, boxW = Math.max(1, r.width), boxH = Math.max(1, r.height);
    if (rImg.naturalWidth > 0 && rImg.naturalHeight > 0) {
      const natRatio = rImg.naturalWidth / rImg.naturalHeight;
      const boxRatio = boxW / boxH;
      if (natRatio > boxRatio) {
        const drawnH = boxW / natRatio;
        boxTop += (boxH - drawnH) * 0.5;
        boxH = drawnH;
      } else {
        const drawnW = boxH * natRatio;
        boxLeft += (boxW - drawnW) * 0.5;
        boxW = drawnW;
      }
    }
    return {
      rx: Math.max(0, Math.min(1, (e.clientX - boxLeft) / Math.max(1, boxW))),
      ry: Math.max(0, Math.min(1, (e.clientY - boxTop) / Math.max(1, boxH))),
      pxDist: (other) => Math.hypot(e.clientX - other.cx, e.clientY - other.cy),
      cx: e.clientX, cy: e.clientY
    };
  }
  rImg.addEventListener('mousedown', (e) => {
    e.preventDefault();
    touchDragStart = Object.assign(imgNormPt(e), { ts: Date.now() });
  });
  window.addEventListener('mouseup', async (e) => {
    if (!touchDragStart || !activeModalDevId) return;
    const start = touchDragStart;
    touchDragStart = null;
    const end = imgNormPt(e);
    const dt = Math.max(45, Math.min(900, Date.now() - start.ts));
    if (end.pxDist(start) > 12) {
      await sendCmd([activeModalDevId], 'touch', {
        action: 'swipe', rx: start.rx, ry: start.ry, rx2: end.rx, ry2: end.ry, durationMs: Math.max(240, dt)
      });
    } else {
      await sendCmd([activeModalDevId], 'touch', {
        action: 'tap', rx: end.rx, ry: end.ry, durationMs: dt > 450 ? dt : 45
      });
    }
  });

  refreshState();
  setInterval(refreshState, 1600);
</script>
</body>
</html>
"""


async def handle_plain_http(
    method: str,
    raw_path: str,
    headers: Dict[str, str],
    body_bytes: bytes,
    writer: asyncio.StreamWriter,
    packages_dir: Path,
    auth_token: str = "",
) -> None:
    parsed_path = urllib.parse.unquote(raw_path.split("?", 1)[0])
    is_authed = _verify_request_token(raw_path, headers, auth_token)
    accept_hdr = headers.get("accept", "").lower()

    # 浏览器直接访问 /admin 或用浏览器打开 / 时直接呈现可视化云控群控大屏
    if method == "GET" and (parsed_path in ("/admin", "/admin/") or (parsed_path == "/" and "text/html" in accept_hdr)):
        await send_http_response(writer, "200 OK", "text/html; charset=utf-8", ADMIN_DASHBOARD_HTML.encode("utf-8"))
        return

    if method == "GET" and parsed_path in ("/", "/status"):
        pkgs = list_hosted_packages(packages_dir)
        info: Dict[str, Any] = {
            "ok": True,
            "service": "iAutoJS Package & Cloud Matrix Server v0.7.0",
            "authRequired": bool(auth_token),
            "onlineDevices": len(AGENTS),
            "hostedPackageCount": len(pkgs),
            "adminDashboard": "/admin",
        }
        if is_authed:
            info["hostedPackages"] = [
                {"code": p.get("code"), "name": p.get("name"), "version": p.get("version")}
                for p in pkgs
            ]
        body = json.dumps(info, ensure_ascii=False, indent=2).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", body)
        return

    # 客户手机端商业卡密激活与防伪离线宽限票据签发接口（带 IP 防爆破限流 + 返回服务器时间戳）
    if method == "POST" and parsed_path == "/api/license/verify":
        peer_info = writer.get_extra_info("peername")
        client_ip = str(peer_info[0]) if isinstance(peer_info, tuple) and peer_info else "unknown"
        if not _check_license_rate_limit(client_ip, limit=24, window_sec=60.0):
            resp = json.dumps({"ok": False, "error": "校验请求过于频繁，请 1 分钟后再试"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "429 Too Many Requests", "application/json; charset=utf-8", resp)
            return
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        pkg_code = _sanitize_log_str(req.get("packageCode"), 48).strip()
        lic_key = _sanitize_log_str(req.get("licenseKey"), 80).strip()
        dev_id = _sanitize_log_str(req.get("deviceId"), 96).strip()
        dev_model = _sanitize_log_str(req.get("deviceModel"), 64).strip()
        if not pkg_code or not lic_key or not dev_id:
            resp = json.dumps({"ok": False, "error": "缺少卡密或设备标识参数"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "400 Bad Request", "application/json; charset=utf-8", resp)
            return

        now_ts = int(time.time())
        async with DATA_STORE_LOCK:
            all_lics = _load_licenses(packages_dir)
            lic = all_lics.get(lic_key)
            if not lic:
                resp = json.dumps({"ok": False, "error": "卡密不存在，请核对输入是否正确"}, ensure_ascii=False).encode("utf-8")
                await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
                return
            if lic.get("disabled"):
                resp = json.dumps({"ok": False, "error": "该卡密已被管理员停用封禁"}, ensure_ascii=False).encode("utf-8")
                await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
                return
            allowed_pkg = str(lic.get("packageCode") or "*")
            if allowed_pkg not in ("*", pkg_code):
                resp = json.dumps({"ok": False, "error": f"该卡密仅限脚本包 #{allowed_pkg} 使用"}, ensure_ascii=False).encode("utf-8")
                await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
                return

            bound: Dict[str, Any] = lic.setdefault("boundDevices", {})
            max_devs = max(1, int(lic.get("maxDevices") or 1))
            if dev_id not in bound and len(bound) >= max_devs:
                resp = json.dumps({"ok": False, "error": f"该卡密绑定手机数已达上限 ({len(bound)}/{max_devs})"}, ensure_ascii=False).encode("utf-8")
                await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
                return

            if not int(lic.get("activatedAtTs") or 0):
                days = max(1, int(lic.get("durationDays") or 30))
                lic["activatedAtTs"] = now_ts
                lic["expiresAtTs"] = now_ts + days * 86400

            exp_ts = int(lic.get("expiresAtTs") or 0)
            if now_ts >= exp_ts:
                exp_str = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(exp_ts))
                resp = json.dumps({"ok": False, "error": f"该卡密已于 {exp_str} 到期"}, ensure_ascii=False).encode("utf-8")
                await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
                return

            bound[dev_id] = {"model": dev_model or "iPhone", "lastVerifyTs": now_ts}
            _save_licenses(packages_dir, all_lics)

        plan_name = str(lic.get("planName") or "商业授权版")
        exp_str = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(exp_ts))
        grace_ts = min(exp_ts, now_ts + 86400)
        sig = compute_license_ticket_sig(pkg_code, lic_key, dev_id, exp_ts, grace_ts, plan_name)
        rem_hours = round(max(0.0, (exp_ts - now_ts) / 3600.0), 1)
        out = {
            "ok": True,
            "planName": plan_name,
            "expiresAt": exp_str,
            "expiresAtTs": exp_ts,
            "graceUntilTs": grace_ts,
            "serverTimeTs": now_ts,
            "remainingHours": rem_hours,
            "ticketSig": sig,
        }
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(out, ensure_ascii=False).encode("utf-8"))
        return

    if not is_authed:
        err = json.dumps({"ok": False, "error": "Unauthorized: invalid or missing server token"}, ensure_ascii=False).encode("utf-8")
        await send_http_response(writer, "401 Unauthorized", "application/json; charset=utf-8", err)
        return

    # 手机端中央共享号池原子领号与战果回传接口
    if method == "POST" and parsed_path == "/api/pool/pop":
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        pool_name = _sanitize_pool_name(req.get("pool"), "default")
        dev_id = _sanitize_log_str(req.get("deviceId"), 80)
        alias = _sanitize_log_str(req.get("alias"), 64)
        qfile = _pools_dir(packages_dir) / f"{pool_name}.queue.json"
        hfile = _pools_dir(packages_dir) / f"{pool_name}.history.jsonl"
        lfile = _pools_dir(packages_dir) / f"{pool_name}.leases.json"

        async with DATA_STORE_LOCK:
            _reclaim_expired_leases(_pools_dir(packages_dir), pool_name)
            arr: list[Any] = []
            if qfile.is_file():
                try:
                    loaded = json.loads(qfile.read_text(encoding="utf-8"))
                    if isinstance(loaded, list):
                        arr = loaded
                except Exception:
                    arr = []
            if not arr:
                item = None
                rem = 0
            else:
                raw_item = arr.pop(0)
                rem = len(arr)
                _atomic_write_json(qfile, arr)
                item = raw_item
                if isinstance(raw_item, str) and raw_item.startswith("{") and raw_item.endswith("}"):
                    try:
                        item = json.loads(raw_item)
                    except Exception:
                        pass
                leases = _load_pool_leases(_pools_dir(packages_dir), pool_name)
                leases.append({"item": raw_item, "deviceId": dev_id, "leasedAtTs": int(time.time())})
                _atomic_write_json(lfile, leases)
                rec = {"ts": time.strftime("%Y-%m-%d %H:%M:%S"), "deviceId": dev_id, "alias": alias, "item": item}
                with hfile.open("a", encoding="utf-8") as hf:
                    hf.write(json.dumps(rec, ensure_ascii=False) + "\n")

        out = {"ok": True, "pool": pool_name, "item": item, "remaining": rem}
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(out, ensure_ascii=False).encode("utf-8"))
        return

    if method == "POST" and parsed_path == "/api/pool/push":
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        pool_name = _sanitize_pool_name(req.get("pool"), "results")
        dev_id = _sanitize_log_str(req.get("deviceId"), 80)
        alias = _sanitize_log_str(req.get("alias"), 64)
        row_data = req.get("data")
        rfile = _pools_dir(packages_dir) / f"{pool_name}.results.jsonl"

        record: Dict[str, Any] = {
            "ts": time.strftime("%Y-%m-%d %H:%M:%S"),
            "deviceAlias": alias,
            "deviceId": dev_id,
        }
        if isinstance(row_data, dict):
            record.update(row_data)
        else:
            record["value"] = row_data

        async with DATA_STORE_LOCK:
            with rfile.open("a", encoding="utf-8") as rf:
                rf.write(json.dumps(record, ensure_ascii=False) + "\n")
            # 若回传的是任务完结结果（支持传入 sourcePool 或默认同名池），自动注销该设备的待处理租约防误回收
            ack_pool = _sanitize_pool_name(req.get("sourcePool") or req.get("pool"), "")
            if ack_pool:
                lfile = _pools_dir(packages_dir) / f"{ack_pool}.leases.json"
                if lfile.is_file():
                    leases = _load_pool_leases(_pools_dir(packages_dir), ack_pool)
                    rem_leases = []
                    removed_one = False
                    for le in leases:
                        if not removed_one and str(le.get("deviceId") or "") == dev_id:
                            removed_one = True
                            continue
                        rem_leases.append(le)
                    if removed_one:
                        _atomic_write_json(lfile, rem_leases)

        out = {"ok": True, "pool": pool_name}
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(out, ensure_ascii=False).encode("utf-8"))
        return

    if method == "GET" and parsed_path == "/api/admin/state":
        pkgs = list_hosted_packages(packages_dir)
        devs = [ag.to_summary_dict() for ag in AGENTS.values()]
        now_ts = int(time.time())
        async with DATA_STORE_LOCK:
            raw_lics = _load_licenses(packages_dir)
            pools_info = _list_pools_summary(packages_dir)
        lic_list = []
        for k, v in sorted(raw_lics.items(), key=lambda kv: kv[1].get("createdAtTs", 0), reverse=True):
            exp_ts = int(v.get("expiresAtTs") or 0)
            lic_list.append({
                "key": k,
                "packageCode": v.get("packageCode", "*"),
                "planName": v.get("planName", "商业授权"),
                "durationDays": v.get("durationDays", 30),
                "maxDevices": v.get("maxDevices", 1),
                "note": v.get("note", ""),
                "disabled": bool(v.get("disabled", False)),
                "activatedAtTs": int(v.get("activatedAtTs") or 0),
                "expiresAtTs": exp_ts,
                "expiresAt": time.strftime("%Y-%m-%d %H:%M", time.localtime(exp_ts)) if exp_ts > 0 else "",
                "expired": bool(exp_ts > 0 and now_ts >= exp_ts),
                "boundDevices": v.get("boundDevices") or {},
            })
        payload = {
            "ok": True,
            "serverVersion": "1.0.1",
            "devices": devs,
            "packages": pkgs,
            "pools": pools_info,
            "licenses": lic_list,
            "logs": list(GLOBAL_LOGS)[-140:],
        }
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(payload, ensure_ascii=False).encode("utf-8"))
        return

    if method == "POST" and parsed_path == "/api/admin/pool":
        if not _is_same_origin_post(headers):
            await send_http_response(writer, "403 Forbidden", "application/json; charset=utf-8", b'{"ok":false,"error":"Cross-origin POST forbidden"}')
            return
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        act = str(req.get("action") or "")
        pool_name = _sanitize_pool_name(req.get("pool"), "tiktok_accounts")
        pdir = _pools_dir(packages_dir)
        async with DATA_STORE_LOCK:
            if act == "push_lines":
                qfile = pdir / f"{pool_name}.queue.json"
                existing: list[Any] = []
                if qfile.is_file():
                    try:
                        loaded = json.loads(qfile.read_text(encoding="utf-8"))
                        if isinstance(loaded, list):
                            existing = loaded
                    except Exception:
                        pass
                def _canon_pool_key(raw_val: Any) -> str:
                    if isinstance(raw_val, (dict, list)):
                        return json.dumps(raw_val, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
                    txt = str(raw_val).strip()
                    if txt.startswith("{") and txt.endswith("}"):
                        try:
                            return json.dumps(json.loads(txt), ensure_ascii=False, sort_keys=True, separators=(",", ":"))
                        except Exception:
                            pass
                    return txt

                dedup = bool(req.get("dedup", True))
                seen = {_canon_pool_key(x) for x in existing} if dedup else set()
                # 同时对已领取历史去重（统一规范化 JSON 键顺序与空白），避免重复导入已跑过的账号
                hfile = pdir / f"{pool_name}.history.jsonl"
                if dedup and hfile.is_file():
                    try:
                        for hline in hfile.read_text(encoding="utf-8").splitlines():
                            if not hline.strip():
                                continue
                            hobj = json.loads(hline)
                            hi = hobj.get("item")
                            if hi is not None:
                                seen.add(_canon_pool_key(hi))
                    except Exception:
                        pass
                added = 0
                for line in req.get("lines") or []:
                    s = str(line).strip()
                    if not s:
                        continue
                    ck = _canon_pool_key(s)
                    if dedup and ck in seen:
                        continue
                    existing.append(s)
                    seen.add(ck)
                    added += 1
                _atomic_write_json(qfile, existing)
                out = {"ok": True, "added": added, "remaining": len(existing)}
            elif act == "clear_queue":
                for suffix in (".queue.json", ".leases.json", ".history.jsonl"):
                    fp = pdir / f"{pool_name}{suffix}"
                    if fp.is_file():
                        fp.unlink()
                out = {"ok": True}
            elif act == "clear_results":
                rfile = pdir / f"{pool_name}.results.jsonl"
                if rfile.is_file():
                    rfile.unlink()
                out = {"ok": True}
            else:
                out = {"ok": False, "error": "未知池操作"}
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(out, ensure_ascii=False).encode("utf-8"))
        return

    if method == "GET" and parsed_path == "/api/admin/pool/export":
        qs = urllib.parse.parse_qs(raw_path.split("?", 1)[1] if "?" in raw_path else "")
        pool_name = _sanitize_pool_name((qs.get("pool") or ["results"])[0], "results")
        rfile = _pools_dir(packages_dir) / f"{pool_name}.results.jsonl"
        rows: list[Dict[str, Any]] = []
        fieldnames: list[str] = []
        async with DATA_STORE_LOCK:
            if rfile.is_file():
                for line in rfile.read_text(encoding="utf-8").splitlines():
                    if not line.strip():
                        continue
                    try:
                        obj = json.loads(line)
                        if isinstance(obj, dict):
                            rows.append(obj)
                            for k in obj.keys():
                                if k not in fieldnames:
                                    fieldnames.append(k)
                    except Exception:
                        pass
        sio = io.StringIO()
        if fieldnames:
            writer_csv = csv.DictWriter(sio, fieldnames=fieldnames)
            writer_csv.writeheader()
            for r in rows:
                writer_csv.writerow({k: _escape_csv_formula(r.get(k, "")) for k in fieldnames})
        csv_bytes = b"\xef\xbb\xbf" + sio.getvalue().encode("utf-8")
        await send_http_response(
            writer,
            "200 OK",
            "text/csv; charset=utf-8",
            csv_bytes,
            extra_headers=f'Content-Disposition: attachment; filename="{pool_name}.csv"\r\n',
        )
        return

    if method == "POST" and parsed_path == "/api/admin/license":
        if not _is_same_origin_post(headers):
            await send_http_response(writer, "403 Forbidden", "application/json; charset=utf-8", b'{"ok":false,"error":"Cross-origin POST forbidden"}')
            return
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        act = str(req.get("action") or "")
        async with DATA_STORE_LOCK:
            all_lics = _load_licenses(packages_dir)
            if act == "create":
                pkg_code = _sanitize_log_str(req.get("packageCode") or "*", 48).strip() or "*"
                days = max(1, min(36500, int(req.get("durationDays") or 30)))
                plan_name = _sanitize_log_str(req.get("planName") or f"{days}天卡", 48)
                max_devs = max(1, min(5000, int(req.get("maxDevices") or 1)))
                cnt = max(1, min(100, int(req.get("count") or 1)))
                note = _sanitize_log_str(req.get("note") or "", 120)
                created_keys = []
                now_ts = int(time.time())
                for _ in range(cnt):
                    parts = [secrets.token_hex(2).upper() for _ in range(3)]
                    new_key = f"IAUTO-{'-'.join(parts)}"
                    all_lics[new_key] = {
                        "packageCode": pkg_code,
                        "durationDays": days,
                        "planName": plan_name,
                        "maxDevices": max_devs,
                        "note": note,
                        "disabled": False,
                        "createdAtTs": now_ts,
                        "activatedAtTs": 0,
                        "expiresAtTs": 0,
                        "boundDevices": {},
                    }
                    created_keys.append(new_key)
                _save_licenses(packages_dir, all_lics)
                out = {"ok": True, "createdKeys": created_keys}
            elif act == "toggle_disable":
                k = str(req.get("key") or "")
                if k in all_lics:
                    all_lics[k]["disabled"] = not bool(all_lics[k].get("disabled"))
                    _save_licenses(packages_dir, all_lics)
                out = {"ok": True}
            elif act == "unbind_devices":
                k = str(req.get("key") or "")
                if k in all_lics:
                    all_lics[k]["boundDevices"] = {}
                    _save_licenses(packages_dir, all_lics)
                out = {"ok": True}
            elif act == "delete":
                k = str(req.get("key") or "")
                all_lics.pop(k, None)
                _save_licenses(packages_dir, all_lics)
                out = {"ok": True}
            else:
                out = {"ok": False, "error": "未知卡密管理操作"}
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", json.dumps(out, ensure_ascii=False).encode("utf-8"))
        return

    if method == "GET" and parsed_path.startswith("/api/admin/frame/"):
        dev_id = parsed_path[len("/api/admin/frame/") :].strip("/")
        ag = AGENTS.get(dev_id)
        if ag is not None and ag.latest_jpeg:
            await send_http_response(writer, "200 OK", "image/jpeg", ag.latest_jpeg)
        else:
            await send_http_response(writer, "200 OK", "image/svg+xml; charset=utf-8", _PLACEHOLDER_SVG)
        return

    if method == "POST" and parsed_path == "/api/admin/command":
        if not _is_same_origin_post(headers):
            err = json.dumps({"ok": False, "error": "Cross-origin POST forbidden"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "403 Forbidden", "application/json; charset=utf-8", err)
            return
        try:
            req = json.loads(body_bytes.decode("utf-8") or "{}")
        except Exception:
            req = {}
        cmd = str(req.get("command") or "")
        raw_targets = req.get("deviceIds")
        if raw_targets == "*" or raw_targets is None:
            targets = list(AGENTS.values())
        elif isinstance(raw_targets, list):
            targets = [AGENTS[str(did)] for did in raw_targets if str(did) in AGENTS]
        else:
            targets = []

        sent = 0
        for ag in targets:
            try:
                if cmd == "run_package":
                    code = str(req.get("packageCode") or "").strip()
                    if code:
                        await ag.send_json("task.start", {
                            "packageCode": code,
                            "forceUpdate": bool(req.get("forceUpdate", True)),
                            "replaceRunning": True,
                        })
                        sent += 1
                elif cmd == "stop":
                    ag.waiting_human = False
                    ag.human_reason = ""
                    await ag.send_json("task.stop", {})
                    sent += 1
                elif cmd == "eval":
                    expr = str(req.get("code") or "")
                    await ag.send_json("cmd.eval", {"code": expr})
                    sent += 1
                elif cmd == "screen_start":
                    mode = str(req.get("mode") or "wall")
                    lease = float(req.get("leaseSeconds") or 60.0)
                    await ag.send_json("screen.start", {"mode": mode, "format": "binary", "leaseSeconds": lease})
                    sent += 1
                elif cmd == "screen_stop":
                    await ag.send_json("screen.stop", {})
                    sent += 1
                elif cmd == "touch":
                    touch_payload: Dict[str, Any] = {"action": str(req.get("action") or "tap")}
                    for k in ("rx", "ry", "rx2", "ry2", "x", "y", "x1", "y1", "x2", "y2", "durationMs", "text", "key"):
                        if k in req and req[k] is not None:
                            touch_payload[k] = req[k]
                    await ag.send_json("cmd.touch", touch_payload)
                    await ag.send_json("screen.start", {"mode": "control", "format": "binary", "leaseSeconds": 45.0})
                    sent += 1
                elif cmd == "human_resume":
                    approved = bool(req.get("approved", True))
                    ag.waiting_human = False
                    ag.human_reason = ""
                    await ag.send_json("human.resume", {"approved": approved})
                    sent += 1
            except Exception:
                pass

        resp = json.dumps({"ok": True, "command": cmd, "dispatched": sent}, ensure_ascii=False).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", resp)
        return

    if method == "GET" and parsed_path in ("/packages", "/packages/"):
        pkgs = list_hosted_packages(packages_dir)
        body = json.dumps({"ok": True, "packages": pkgs}, ensure_ascii=False, indent=2).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", body)
        return

    if method == "GET" and parsed_path.startswith("/packages/"):
        rel = parsed_path[len("/packages/") :].strip("/")
        if not rel or "\x00" in rel:
            err = json.dumps({"ok": False, "error": "非法路径请求"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "400 Bad Request", "application/json; charset=utf-8", err)
            return
        # 显式拦截敏感文件、隐藏文件、卡密库与号池目录，彻底封堵静态路由泄漏风险
        rel_parts = [p.lower() for p in rel.replace("\\", "/").split("/") if p]
        if any(
            p.startswith(".")
            or p in ("pools", "licenses.json", "licenses.json.migrated", "server_data")
            or p.endswith((".jsonl", ".tmp", ".key", ".p12", ".p8"))
            for p in rel_parts
        ):
            err = json.dumps({"ok": False, "error": "禁止访问受保护文件"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "403 Forbidden", "application/json; charset=utf-8", err)
            return
        root_resolved = packages_dir.resolve()
        candidate = (root_resolved / rel).resolve()
        try:
            candidate.relative_to(root_resolved)
            in_root = True
        except ValueError:
            in_root = False
        if not in_root or not candidate.is_file():
            err = json.dumps({"ok": False, "error": f"未找到脚本包文件: {_sanitize_log_str(rel, 80)}"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "404 Not Found", "application/json; charset=utf-8", err)
            return

        if candidate.suffix == ".json":
            ctype = "application/json; charset=utf-8"
        elif candidate.suffix == ".iaenc":
            ctype = "application/octet-stream"
        else:
            ctype = mimetypes.guess_type(candidate.name)[0] or "application/octet-stream"

        raw_bytes = candidate.read_bytes()
        print(f"📦 [脚本包下载] GET /packages/{_sanitize_log_str(rel, 120)} ({len(raw_bytes)} bytes)")
        await send_http_response(writer, "200 OK", ctype, raw_bytes)
        return

    await send_http_response(writer, "404 Not Found", "text/plain; charset=utf-8", b"Not Found")


async def handle_client(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    packages_dir: Path,
    auth_token: str = "",
) -> None:
    peer = _sanitize_log_str(writer.get_extra_info("peername"), 80)
    agent = ConnectedAgent(writer, peer)
    try:
        req_block = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=15.0)
        if len(req_block) > 32768:
            await send_http_response(writer, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", b"Header Too Large")
            return
        lines = req_block.decode("utf-8", errors="replace").split("\r\n")
        req_parts = (lines[0] if lines else "GET / HTTP/1.1").split(" ")
        method = req_parts[0].upper() if len(req_parts) >= 1 else "GET"
        raw_path = req_parts[1] if len(req_parts) >= 2 else "/"

        headers: Dict[str, str] = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        ws_key = headers.get("sec-websocket-key")
        if not ws_key:
            try:
                cl = max(0, int(headers.get("content-length", "0") or "0"))
            except ValueError:
                await send_http_response(writer, "400 Bad Request", "application/json; charset=utf-8", b'{"ok":false,"error":"Invalid Content-Length"}')
                return
            if cl > 4 * 1024 * 1024:
                await send_http_response(writer, "413 Payload Too Large", "text/plain; charset=utf-8", b"Payload Too Large")
                return
            body_bytes = await asyncio.wait_for(reader.readexactly(cl), timeout=15.0) if cl > 0 else b""
            await handle_plain_http(method, raw_path, headers, body_bytes, writer, packages_dir, auth_token=auth_token)
            return

        if not _verify_request_token(raw_path, headers, auth_token):
            err = json.dumps({"ok": False, "error": "Unauthorized WebSocket handshake"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "401 Unauthorized", "application/json; charset=utf-8", err)
            return

        accept = base64.b64encode(hashlib.sha1((ws_key + WS_GUID).encode("ascii")).digest()).decode("ascii")
        handshake = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        )
        writer.write(handshake.encode("ascii"))
        await writer.drain()

        await agent.send_json("server.welcome", {"serverVersion": "1.0.1"})

        # 支持 RFC 6455 分片帧重组 (URLSessionWebSocketTask 发送 >16KB 验证码大截图时会自动拆为 FIN=0 + opcode=0x0 延续帧)
        frag_opcode: Optional[int] = None
        frag_buf = bytearray()

        while True:
            frame = await ws_read_frame(reader)
            if frame is None:
                break
            fin, raw_opcode, raw_data = frame
            agent.last_seen = time.time()

            # 控制帧 (Close/Ping/Pong) 可随时穿插在数据分片帧之间，必须立即响应且不破坏分片缓冲
            if raw_opcode == 0x8:
                break
            if raw_opcode == 0x9:
                await agent.send_frame_locked(0xA, raw_data[:125])
                continue
            if raw_opcode == 0xA:
                continue

            if not fin:
                if raw_opcode != 0x0:
                    frag_opcode = raw_opcode
                    frag_buf.clear()
                elif frag_opcode is None:
                    raise ValueError("收到孤立的 WebSocket 延续帧 (opcode=0x0)")
                if len(frag_buf) + len(raw_data) > MAX_WS_FRAME_BYTES:
                    raise ValueError("WebSocket 分片重组后总大小超过 16MB 上限")
                frag_buf.extend(raw_data)
                continue

            if raw_opcode == 0x0:
                if frag_opcode is None:
                    raise ValueError("收到孤立的 WebSocket 结尾延续帧")
                if len(frag_buf) + len(raw_data) > MAX_WS_FRAME_BYTES:
                    raise ValueError("WebSocket 分片重组后总大小超过 16MB 上限")
                frag_buf.extend(raw_data)
                opcode = frag_opcode
                data = bytes(frag_buf)
                frag_opcode = None
                frag_buf.clear()
            else:
                frag_opcode = None
                frag_buf.clear()
                opcode = raw_opcode
                data = raw_data

            if opcode == 0x2:
                if len(data) > 16 and data[:4] == b"IAJS":
                    _, _mode, w_pt, h_pt = struct.unpack("!BBHH", data[4:10])
                    if w_pt > 0 and h_pt > 0:
                        agent.screen_w_pt = w_pt
                        agent.screen_h_pt = h_pt
                    agent.latest_jpeg = data[16:]
                    agent.latest_jpeg_ts = time.time()
                continue
            if opcode == 0x1:
                msg = json.loads(data.decode("utf-8"))
                mtype = _sanitize_log_str(msg.get("type"), 64)
                payload = msg.get("payload") or {}
                if mtype == "agent.register":
                    agent.device_id = _sanitize_log_str(payload.get("deviceId") or msg.get("deviceId") or peer, 80)
                    agent.alias = _sanitize_log_str(payload.get("alias") or agent.device_id, 64)
                    agent.info = payload
                    if payload.get("widthPt"):
                        agent.screen_w_pt = int(payload.get("widthPt") or 375)
                    if payload.get("heightPt"):
                        agent.screen_h_pt = int(payload.get("heightPt") or 667)
                    AGENTS[agent.device_id] = agent
                    hp = payload.get("health") or {}
                    _push_global_log(agent.device_id, agent.alias, "INFO", "", f"设备已上线 ({hp.get('modelName') or payload.get('machine')} iOS {payload.get('systemVersion')})")
                    print(
                        f"\n✅ [设备上线] {agent.alias} ({agent.device_id}) | "
                        f"{_sanitize_log_str(hp.get('modelName') or payload.get('machine'), 48)} iOS {_sanitize_log_str(payload.get('systemVersion'), 24)} | "
                        f"内存={_sanitize_log_str(hp.get('footprintMB'), 16)}MB 电量={_sanitize_log_str(hp.get('battery'), 16)}% | IP={_sanitize_log_str(payload.get('wifiIP'), 48)}"
                    )
                elif mtype == "agent.heartbeat":
                    agent.heartbeat = payload
                    if not payload.get("waitingHuman"):
                        agent.waiting_human = False
                        agent.human_reason = ""
                    hp = payload.get("health") or {}
                    print(
                        f"💓 [心跳] {agent.alias}: 运行中={bool(payload.get('jsRunning'))} "
                        f"内存={_sanitize_log_str(hp.get('footprintMB'), 16)}MB 温度={_sanitize_log_str(hp.get('thermalState'), 24)} 前台={_sanitize_log_str(payload.get('foregroundApp'), 64)}"
                    )
                elif mtype == "log.batch":
                    for item in (payload.get("items") or [])[:200]:
                        lv = _sanitize_log_str(item.get("level"), 12)
                        ts_str = _sanitize_log_str(item.get("ts"), 24)
                        m_str = _sanitize_log_str(item.get("msg"), 500)
                        _push_global_log(agent.device_id, agent.alias, lv, ts_str, m_str)
                        print(f"📜 [{agent.alias}] [{ts_str}] [{lv}] {m_str}")
                elif mtype == "human.required":
                    reason_str = _sanitize_log_str(payload.get("reason"), 160)
                    agent.waiting_human = True
                    agent.human_reason = reason_str
                    shot_b64 = payload.get("screenshotBase64")
                    if isinstance(shot_b64, str) and len(shot_b64) >= 16:
                        try:
                            agent.latest_jpeg = base64.b64decode(shot_b64)
                            agent.latest_jpeg_ts = time.time()
                        except Exception:
                            pass
                    _push_global_log(agent.device_id, agent.alias, "WARN", "", f"⚠️ 请求人工过验证: {reason_str}")
                    print(f"⚠️ [人工接管请求] {agent.alias}: 原因={reason_str} (打开 http://127.0.0.1:9100/admin 网页远程代滑，或输入 `resume` 放行)")
                elif mtype == "task.ack":
                    t_id = _sanitize_log_str(payload.get("taskId") or msg.get("id"), 64)
                    t_ok = bool(payload.get("ok"))
                    t_act = _sanitize_log_str(payload.get("action") or "start", 24)
                    agent.last_task_id = t_id
                    agent.last_task_status = f"已受理({t_act})" if t_ok else f"启动被拒({payload.get('error', '')})"
                    _push_global_log(agent.device_id, agent.alias, "INFO" if t_ok else "WARN", "", f"任务回执 #{t_id[:8]}: {agent.last_task_status}")
                elif mtype == "task.finished":
                    t_id = _sanitize_log_str(payload.get("taskId") or msg.get("id"), 64)
                    t_ok = bool(payload.get("ok"))
                    t_err = _sanitize_log_str(payload.get("error") or "", 160)
                    agent.last_task_id = t_id
                    agent.last_task_status = "已完成" if t_ok else f"失败: {t_err}"
                    _push_global_log(agent.device_id, agent.alias, "INFO" if t_ok else "ERROR", "", f"任务结束 #{t_id[:8]}: {agent.last_task_status}")
                    print(f"🏁 [{agent.alias}] 任务结束 #{t_id[:8]}: {agent.last_task_status}")
                elif mtype == "cmd.result":
                    ok_flag = payload.get("ok")
                    res_txt = str(payload.get("result") if ok_flag else payload.get("error") or "")
                    agent.last_eval_result = _sanitize_log_str(res_txt, 600)
                    _push_global_log(agent.device_id, agent.alias, "JS", "", f"Eval 结果: {agent.last_eval_result}")
                    print(f"📩 [{agent.alias}] Eval 结果: {agent.last_eval_result}")
                else:
                    print(f"📩 [{agent.alias or peer}] {mtype}: {_sanitize_log_str(json.dumps(payload, ensure_ascii=False), 240)}")
    except (asyncio.IncompleteReadError, asyncio.TimeoutError, asyncio.LimitOverrunError, ConnectionResetError):
        pass
    except Exception as exc:
        print(f"[连接断开] {peer}: {_sanitize_log_str(exc, 160)}")
    finally:
        if agent.device_id and AGENTS.get(agent.device_id) is agent:
            del AGENTS[agent.device_id]
            print(f"❌ [设备离线] {agent.alias} ({agent.device_id})")
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass


async def interactive_console(packages_dir: Path) -> None:
    loop = asyncio.get_running_loop()
    print("命令提示: pkgs | runpkg <脚本编号> | list | eval <JS代码> | stop | resume | wall | wallstop")
    while True:
        line = await loop.run_in_executor(None, sys_input_line)
        if line is None:
            break
        cmd = line.strip()
        if not cmd:
            continue
        if cmd == "pkgs":
            pkgs = list_hosted_packages(packages_dir)
            print(f"当前服务器已托管加密脚本包 ({len(pkgs)} 个，目录: {packages_dir}):")
            for p in pkgs:
                print(f"  - 编号 #{p.get('code')}: 《{p.get('name')}》v{p.get('version')} (更新于 {p.get('updatedAt')})")
        elif cmd.startswith("runpkg "):
            code = cmd[7:].strip()
            for ag in list(AGENTS.values()):
                await ag.send_json("task.start", {"packageCode": code, "forceUpdate": True})
            print(f"已向 {len(AGENTS)} 台在线手机群发下载并运行 #{code} 脚本包指令")
        elif cmd == "list":
            print(f"当前在线设备 ({len(AGENTS)} 台):")
            for dev_id, ag in AGENTS.items():
                print(f"  - {ag.alias} ({dev_id}) @ {ag.peer}")
        elif cmd.startswith("eval "):
            expr = cmd[5:].strip()
            for ag in list(AGENTS.values()):
                await ag.send_json("cmd.eval", {"code": expr})
        elif cmd == "stop":
            for ag in list(AGENTS.values()):
                await ag.send_json("task.stop", {})
        elif cmd == "resume":
            for ag in list(AGENTS.values()):
                await ag.send_json("human.resume", {"approved": True})
        elif cmd == "wall":
            for ag in list(AGENTS.values()):
                await ag.send_json("screen.start", {"mode": "wall", "format": "binary", "leaseSeconds": 60})
        elif cmd == "wallstop":
            for ag in list(AGENTS.values()):
                await ag.send_json("screen.stop", {})


def sys_input_line() -> Optional[str]:
    try:
        return input("cloud> ")
    except EOFError:
        return None


def _normalize_ip_str(raw_ip: str) -> str:
    clean = raw_ip.split("%", 1)[0].strip()
    try:
        obj = ipaddress.ip_address(clean)
        if isinstance(obj, ipaddress.IPv6Address) and obj.ipv4_mapped:
            return str(obj.ipv4_mapped)
        return str(obj)
    except ValueError:
        return clean


def _is_allowed_relay_target(
    peer_ip_str: str,
    target_ip_str: str,
    target_port: int,
    allow_lan_relay: bool = False,
) -> bool:
    """
    安全边界：
    1. 目标端口严格限定为 iOS 系统配对与 CoreDevice 隧道端口（lockdownd:62078 或 remotepairing/CDTunnel:49152~65535），
       彻底封堵借 :9101 探测或连接手机 :8900 Web Studio 及内网 SSH/SMB/Redis/MySQL/HTTP 等业务端口！
    2. 默认仅允许反射回发起请求的这台手机自身 IP (`norm_target == norm_peer`)；
       仅当显式开启 `--allow-lan-relay`（跨子网 NAT 机房）时放行私网设备且仍严格限制上述苹果系统配对端口。
    """
    if not (target_port == 62078 or 49152 <= target_port <= 65535):
        return False
    norm_peer = _normalize_ip_str(peer_ip_str)
    norm_target = _normalize_ip_str(target_ip_str)
    try:
        t_ip = ipaddress.ip_address(norm_target)
    except ValueError:
        return False
    if t_ip.is_loopback or t_ip.is_unspecified or t_ip.is_multicast:
        return False
    if norm_target == norm_peer:
        return True
    if allow_lan_relay and t_ip.is_private:
        return True
    return False


import urllib.request

_ACTIVE_IOS15_WIRELESS_JOBS: set[str] = set()
_IOS15_IP_TO_UDID_CACHE: dict[str, str] = {}
_DIRECT_RELAY_HTTP_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _relay_phone_http_json(phone_ip: str, method: str, path: str, body: Optional[dict] = None, timeout: float = 12.0) -> dict:
    url = f"http://{phone_ip}:8900{path}"
    raw_body = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if raw_body is not None else {}
    req = urllib.request.Request(url, data=raw_body, headers=headers, method=method)
    with _DIRECT_RELAY_HTTP_OPENER.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _load_cached_lockdown_pair_record(udid: str) -> Optional[dict]:
    if not udid:
        return None
    import plistlib

    candidates = [
        Path(__file__).resolve().parent.parent / ".iauto" / "lockdown_cache" / f"{udid}.plist",
        Path(os.environ.get("ALLUSERSPROFILE", r"C:\ProgramData")) / "Apple" / "Lockdown" / f"{udid}.plist",
        Path("/var/db/lockdown") / f"{udid}.plist",
        Path("/var/lib/lockdown") / f"{udid}.plist",
    ]
    for p in candidates:
        try:
            if p.is_file():
                obj = plistlib.loads(p.read_bytes())
                if isinstance(obj, dict) and obj.get("HostCertificate"):
                    return obj
        except Exception:
            pass
    return None


async def _assist_ios15_wireless_self_activation(phone_ip: str, quiet: bool = False) -> bool:
    """
    针对 iOS 15/16 (如 iPhone 6s Plus / iPhone 7)：
    当手机冷启动向 :9101 发起 lockdownd:62078 无线自激活请求时，利用服务端标准 OpenSSL 栈纯无线免 USB 秒级完成 testmanagerd DTX 授权，
    彻底规避 iOS 15 testmanagerd.lockdown.secure SecureTransport 对移动端 rustls 扩展的兼容性断连！
    """
    if phone_ip in _ACTIVE_IOS15_WIRELESS_JOBS:
        # 若已有同 IP 并发无线激活协程在跑，等待其完成再返回，避免手机端提前跌落到 10.7.0.1 超时路径
        for _ in range(50):
            if phone_ip not in _ACTIVE_IOS15_WIRELESS_JOBS:
                break
            await asyncio.sleep(0.2)
        try:
            st_chk = await asyncio.to_thread(_relay_phone_http_json, phone_ip, "GET", "/api/status", None, 2.0)
            return bool(isinstance(st_chk, dict) and st_chk.get("driverActive"))
        except Exception:
            return False

    _ACTIVE_IOS15_WIRELESS_JOBS.add(phone_ip)
    try:
        # 手机杀后台极速重开时旧 socket TIME_WAIT 最长可持续 25~60s，后台协程耐心轮询最长 ~72s，确保 :8900 一恢复即刻秒激活！
        st: Optional[dict] = None
        for _ in range(180):
            try:
                st = await asyncio.to_thread(_relay_phone_http_json, phone_ip, "GET", "/api/status", None, 1.5)
                if isinstance(st, dict):
                    break
            except Exception:
                await asyncio.sleep(0.4)
        if not isinstance(st, dict):
            return False
        if st.get("driverActive"):
            return True
        pid = int(st.get("pid") or 0)
        sys_ver = str(st.get("systemVersion") or "15.0").split(".")[0]
        major = int(sys_ver) if sys_ver.isdigit() else 15
        if pid <= 0 or major >= 17:
            return False

        from typing import cast
        from pymobiledevice3.dtx import NSUUID
        from pymobiledevice3.lockdown import create_using_mobdev2, create_using_tcp
        from pymobiledevice3.services.dvt.testmanaged.dtx_services import XCTestManager_DaemonConnectionInterface
        from pymobiledevice3.services.dvt.testmanaged.xcuitest import ProxyIdeToDaemonService, _TestManagerProvider

        cache_dir = Path(__file__).resolve().parent.parent / ".iauto" / "lockdown_cache"
        idx_file = cache_dir / "ip_index.json"
        cached_udid = _IOS15_IP_TO_UDID_CACHE.get(phone_ip, "")
        if not cached_udid and idx_file.is_file():
            try:
                cached_udid = str(json.loads(idx_file.read_text("utf-8")).get(phone_ip) or "")
            except Exception:
                cached_udid = ""

        ld = None
        if cached_udid:
            try:
                pr = _load_cached_lockdown_pair_record(cached_udid)
                ld = await asyncio.wait_for(
                    create_using_tcp(hostname=phone_ip, identifier=cached_udid, pair_record=pr, autopair=False),
                    timeout=3.5,
                )
            except Exception:
                ld = None

        # 若手机换了 DHCP 新 IP，优先仅在 .iauto/lockdown_cache/*.plist 专属设备池中快速匹配（0.1s 级，免扫系统上百个历史无关 plist），未命中再走 mobdev2 全量匹配
        if ld is None and cache_dir.is_dir():
            import plistlib
            for p_file in cache_dir.glob("*.plist"):
                cand_udid = p_file.stem
                if cand_udid == cached_udid:
                    continue
                try:
                    pr_cand = plistlib.loads(p_file.read_bytes())
                    ld = await asyncio.wait_for(
                        create_using_tcp(hostname=phone_ip, identifier=cand_udid, pair_record=pr_cand, autopair=False),
                        timeout=2.5,
                    )
                    cached_udid = cand_udid
                    break
                except Exception:
                    ld = None

        if ld is None:
            ld = await asyncio.wait_for(create_using_mobdev2(hostname=phone_ip), timeout=25.0)

        udid = str(ld.udid or cached_udid or "")
        if udid:
            _IOS15_IP_TO_UDID_CACHE[phone_ip] = udid
            try:
                cache_dir.mkdir(parents=True, exist_ok=True)
                idx_map = json.loads(idx_file.read_text("utf-8")) if idx_file.is_file() else {}
                if idx_map.get(phone_ip) != udid:
                    idx_map[phone_ip] = udid
                    idx_file.write_text(json.dumps(idx_map, indent=2), encoding="utf-8")
            except Exception:
                pass
        try:
            sid = NSUUID.uuid4()
            sid_str = str(sid).upper()
            ctrl_tm = _TestManagerProvider(ld)
            main_tm = _TestManagerProvider(ld)
            async with ctrl_tm, main_tm:
                ctrl_proxy = ProxyIdeToDaemonService(ctrl_tm)
                main_proxy = ProxyIdeToDaemonService(main_tm)
                async with ctrl_proxy, main_proxy:
                    ctrl_daemon = cast(XCTestManager_DaemonConnectionInterface, ctrl_proxy.service.remote_service)
                    main_daemon = cast(XCTestManager_DaemonConnectionInterface, main_proxy.service.remote_service)
                    await ctrl_daemon.init_ctrl_session(major)
                    await main_daemon._IDE_initiateSessionWithIdentifier_forClient_atPath_protocolVersion_(
                        sid, "iAutoJS", "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild", 36
                    )
                    auth_ok = await ctrl_daemon.authorize_test(major, pid)
                    if not auth_ok:
                        return False
                    await asyncio.to_thread(
                        _relay_phone_http_json, phone_ip, "POST", "/api/probe/xctest", {"sessionUUID": sid_str}, 8.0
                    )
                    try:
                        await asyncio.to_thread(
                            _relay_phone_http_json,
                            phone_ip,
                            "POST",
                            "/api/eval",
                            {"code": "setDriverSettings({ waitForQuiescence: false, snapshotTimeoutMs: 6000 })"},
                            5.0,
                        )
                    except Exception:
                        pass
                    await asyncio.to_thread(_relay_phone_http_json, phone_ip, "POST", "/api/probe/session", {}, 6.0)
                    await asyncio.to_thread(
                        _relay_phone_http_json, phone_ip, "POST", "/api/probe/enable-automation", {}, 15.0
                    )
                    if not quiet:
                        print(f"🎉 [iOS {major} 纯无线秒级自激活成功] 手机 {phone_ip} (UDID:{udid[:10]}..., PID={pid}) 驱动已就绪！")
                    return True
        finally:
            await ld.close()
    except Exception as exc:
        if not quiet:
            print(f"⚠️ [iOS 15/16 无线代激活提示] {phone_ip}: {exc}")
        return False
    finally:
        _ACTIVE_IOS15_WIRELESS_JOBS.discard(phone_ip)


async def _pipe_tcp_stream(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            chunk = await reader.read(65536)
            if not chunk:
                break
            writer.write(chunk)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass


async def handle_self_activate_relay_client(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    quiet: bool = False,
    allow_lan_relay: bool = False,
) -> None:
    """
    iOS 17.4 ~ iOS 27+ 零插线重开自激活单端口 SOCKS5 反射器 (:9101)
    解决苹果 remotepairingdeviced:49152 拒绝手机本机普通网卡 IP 自连的限制，无需开启假 VPN，与小火箭 100% 共存！
    """
    peer_info = writer.get_extra_info("peername")
    peer_ip = str(peer_info[0]) if isinstance(peer_info, (tuple, list)) and peer_info else ""
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except Exception:
            pass

    up_writer: Optional[asyncio.StreamWriter] = None
    try:
        greeting = await asyncio.wait_for(reader.readexactly(2), timeout=4.0)
        ver, nmethods = greeting[0], greeting[1]
        if ver != 0x05 or nmethods <= 0:
            return
        await asyncio.wait_for(reader.readexactly(nmethods), timeout=4.0)
        writer.write(b"\x05\x00")
        await writer.drain()

        req_hdr = await asyncio.wait_for(reader.readexactly(4), timeout=5.0)
        r_ver, cmd, _rsv, atyp = req_hdr[0], req_hdr[1], req_hdr[2], req_hdr[3]
        if r_ver != 0x05 or cmd != 0x01:
            writer.write(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
            return

        if atyp == 0x01:
            target_ip = str(ipaddress.IPv4Address(await asyncio.wait_for(reader.readexactly(4), timeout=4.0)))
        elif atyp == 0x04:
            target_ip = str(ipaddress.IPv6Address(await asyncio.wait_for(reader.readexactly(16), timeout=4.0)))
        elif atyp == 0x03:
            dlen = (await asyncio.wait_for(reader.readexactly(1), timeout=4.0))[0]
            target_ip = (await asyncio.wait_for(reader.readexactly(dlen), timeout=4.0)).decode("utf-8", errors="replace")
        else:
            writer.write(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
            return

        target_port = struct.unpack("!H", await asyncio.wait_for(reader.readexactly(2), timeout=4.0))[0]

        if not _is_allowed_relay_target(peer_ip, target_ip, target_port, allow_lan_relay=allow_lan_relay):
            if not quiet:
                print(f"⚠️ [反射拦截] 拒绝非授权目标或端口: {_sanitize_log_str(peer_ip, 48)} -> {_sanitize_log_str(target_ip, 64)}:{target_port}")
            writer.write(b"\x05\x02\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
            return

        try:
            up_reader, up_writer = await asyncio.wait_for(
                asyncio.open_connection(_normalize_ip_str(target_ip), target_port),
                timeout=4.0,
            )
        except Exception as conn_exc:
            if not quiet:
                print(f"⚠️ [反射连接失败] {target_ip}:{target_port} -> {conn_exc}")
            writer.write(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
            return

        up_sock = up_writer.get_extra_info("socket")
        if up_sock is not None:
            try:
                up_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except Exception:
                pass

        writer.write(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        await writer.drain()

        if target_port == 62078:
            # 针对 iOS 15/16：立即派发独立后台任务（用 asyncio.wait 而非 wait_for，超时绝不 cancel 后台任务，
            # 确保就算杀后台重开 :8900 经历 27s TIME_WAIT 也能在恢复瞬间 100% 完成无线激活！）
            assist_task = asyncio.create_task(
                _assist_ios15_wireless_self_activation(_normalize_ip_str(target_ip), quiet=quiet)
            )
            done, _ = await asyncio.wait({assist_task}, timeout=16.0)
            if done:
                try:
                    if assist_task.result():
                        return
                except Exception:
                    pass
            else:
                return

        if not quiet:
            tag = "RPPairing握手" if target_port == 49152 else f"CDTunnel隧道({target_port})"
            print(f"⚡ [无线重开自激活反射] 手机 {_normalize_ip_str(peer_ip)} -> {target_ip}:{target_port} [{tag}] 已接通")

        await asyncio.gather(
            _pipe_tcp_stream(reader, up_writer),
            _pipe_tcp_stream(up_reader, writer),
            return_exceptions=True,
        )
    except Exception:
        pass
    finally:
        if up_writer is not None:
            try:
                up_writer.close()
            except Exception:
                pass
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass


def is_local_port_listening(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.25):
            return True
    except OSError:
        return False


def ensure_relay_daemon_in_background(relay_port: int = 9101) -> bool:
    """在电脑后台静默启动零弹窗且完全脱离父终端 Job Object 的 :9101 无线重开自激活反射守护进程"""
    if is_local_port_listening(relay_port):
        return True
    py_exe = Path(sys.executable)
    pyw_exe = py_exe.with_name("pythonw.exe")
    runner_exe = str(pyw_exe if (os.name == "nt" and pyw_exe.is_file()) else py_exe)
    script_path = str(Path(__file__).resolve())

    # Windows 下优先通过 WMI Win32_Process.Create 由系统 WmiPrvSE 托管启动，100% 脱离任何 CLI / IDE 临时终端 Job 生命周期！
    if os.name == "nt":
        try:
            cmd_str = f'"{runner_exe}" "{script_path}" --relay-only --relay-port {int(relay_port)} --quiet'
            subprocess.run(
                [
                    "powershell",
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    f"Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{{ CommandLine = '{cmd_str}'; CurrentDirectory = '{str(PROJECT_ROOT)}' }} | Out-Null",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=6,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000),
            )
            for _ in range(15):
                if is_local_port_listening(relay_port):
                    return True
                time.sleep(0.12)
        except Exception:
            pass

    creation_flags = 0
    if os.name == "nt":
        creation_flags = (
            getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
            | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
            | getattr(subprocess, "DETACHED_PROCESS", 0x00000008)
            | getattr(subprocess, "CREATE_BREAKAWAY_FROM_JOB", 0x01000000)
        )
    popen_kwargs: Dict[str, Any] = dict(
        cwd=str(PROJECT_ROOT),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=creation_flags,
        close_fds=True,
    )
    if os.name != "nt":
        popen_kwargs["start_new_session"] = True
    try:
        subprocess.Popen(
            [
                runner_exe,
                script_path,
                "--relay-only",
                "--relay-port",
                str(relay_port),
                "--quiet",
            ],
            **popen_kwargs,
        )
        for _ in range(12):
            if is_local_port_listening(relay_port):
                return True
            time.sleep(0.1)
    except Exception:
        pass
    return is_local_port_listening(relay_port)


async def relay_only_async(host: str, relay_port: int, quiet: bool = False, allow_lan_relay: bool = False) -> None:
    relay_srv = await asyncio.start_server(
        lambda r, w: handle_self_activate_relay_client(r, w, quiet=quiet, allow_lan_relay=allow_lan_relay),
        host,
        relay_port,
    )
    if not quiet:
        print(f"⚡ iAutoJS 无线重开自激活反射服务已启动: {host}:{relay_port}")
    async with relay_srv:
        await relay_srv.serve_forever()


async def main_async(
    host: str,
    port: int,
    relay_port: int,
    packages_dir: Path,
    no_repl: bool = False,
    auth_token: str = "",
    allow_lan_relay: bool = False,
) -> None:
    packages_dir.mkdir(parents=True, exist_ok=True)
    server = await asyncio.start_server(
        lambda r, w: handle_client(r, w, packages_dir, auth_token=auth_token),
        host,
        port,
    )
    relay_srv = None
    relay_status = f"已在后台守护运行 (:{relay_port})"
    try:
        relay_srv = await asyncio.start_server(
            lambda r, w: handle_self_activate_relay_client(r, w, quiet=False, allow_lan_relay=allow_lan_relay),
            host,
            relay_port,
        )
        relay_status = f"随本服同步开启 (:{relay_port})"
    except OSError:
        pass

    pkgs = list_hosted_packages(packages_dir)
    auth_desc = "已启用 Token 鉴权保护" if auth_token else "开放模式 (公网部署建议加 --token <口令>)"
    print("==========================================================================")
    print(f" ☁️ iAutoJS v1.0.1 脚本包下载 · 群控大屏 · 中央号池 · 商业卡密服务器已启动！")
    print(f" 🖥️ 网页可视化群控后台 : http://127.0.0.1:{port}/admin  (投屏墙 / 中央号池 / 在线发卡)")
    print(f" 📦 手机输编号下载地址 : http://<服务器IP>:{port}  (托管目录: {packages_dir}, 现有 {len(pkgs)} 个包)")
    print(f" 🔗 手机群控 WebSocket : ws://<服务器IP>:{port}/ws/v1/agent")
    print(f" 🔒 服务端访问鉴权模式 : {auth_desc}")
    print(f" ⚡ 杀后台无线自激活镜 : {relay_status} (仅限苹果配对端口反射)")
    print("==========================================================================")
    if not no_repl:
        asyncio.create_task(interactive_console(packages_dir))
    if relay_srv is not None:
        async with server, relay_srv:
            await asyncio.gather(server.serve_forever(), relay_srv.serve_forever())
    else:
        async with server:
            await server.serve_forever()


def main() -> int:
    ap = argparse.ArgumentParser(description="iAutoJS v1.0.1 脚本包编号下载、云控群控与无线自激活反射服务器")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=9100)
    ap.add_argument("--relay-port", type=int, default=9101, help="iOS 17.4~27 无线重开自激活单端口 SOCKS5 反射端口")
    ap.add_argument("--relay-only", action="store_true", help="仅运行轻量无线自激活反射服务 (:9101)")
    ap.add_argument("--ensure-relay-daemon", action="store_true", help="确保后台 :9101 自激活反射守护已启动并立即退出")
    ap.add_argument("--allow-lan-relay", action="store_true", help="允许跨子网私网设备通过 :9101 反射苹果配对端口 (49152~65535/62078)")
    ap.add_argument("--token", default=os.environ.get("IAUTO_CLOUD_TOKEN", "").strip(), help="可选：云控与脚本包下载访问 Token（也可设环境变量 IAUTO_CLOUD_TOKEN）")
    ap.add_argument("--quiet", action="store_true", help="静默运行不输出日志")
    ap.add_argument("--packages-dir", default=str(PACKAGES_ROOT), help="托管打包脚本文件夹的根目录")
    ap.add_argument("--no-repl", action="store_true", help="后台守护模式（不读取交互式 stdin）")
    args = ap.parse_args()
    if args.ensure_relay_daemon:
        ok = ensure_relay_daemon_in_background(args.relay_port)
        return 0 if ok else 1
    try:
        if args.relay_only:
            asyncio.run(relay_only_async(args.host, args.relay_port, quiet=args.quiet, allow_lan_relay=args.allow_lan_relay))
        else:
            asyncio.run(
                main_async(
                    args.host,
                    args.port,
                    args.relay_port,
                    Path(args.packages_dir).resolve(),
                    no_repl=args.no_repl,
                    auth_token=args.token.strip(),
                    allow_lan_relay=args.allow_lan_relay,
                )
            )
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
