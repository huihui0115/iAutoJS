#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.5.0 自建服务器参考实现（纯 Python 标准库 asyncio，零第三方依赖！单端口同时承载两项核心服务）：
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
import hashlib
import hmac
import ipaddress
import json
import mimetypes
import os
import re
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
        self.last_seen = time.time()
        self.send_lock = asyncio.Lock()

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
) -> None:
    hdr = (
        f"HTTP/1.1 {status}\r\n"
        f"Content-Type: {content_type}\r\n"
        f"Content-Length: {len(body)}\r\n"
        "X-Content-Type-Options: nosniff\r\n"
        "Connection: close\r\n\r\n"
    ).encode("utf-8")
    writer.write(hdr + body)
    await writer.drain()
    writer.close()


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


async def handle_plain_http(
    method: str,
    raw_path: str,
    headers: Dict[str, str],
    writer: asyncio.StreamWriter,
    packages_dir: Path,
    auth_token: str = "",
) -> None:
    parsed_path = urllib.parse.unquote(raw_path.split("?", 1)[0])
    is_authed = _verify_request_token(raw_path, headers, auth_token)

    if method == "GET" and parsed_path in ("/", "/status"):
        pkgs = list_hosted_packages(packages_dir)
        info: Dict[str, Any] = {
            "ok": True,
            "service": "iAutoJS Package & Cloud Server v0.5.0",
            "authRequired": bool(auth_token),
            "onlineDevices": len(AGENTS),
            "hostedPackageCount": len(pkgs),
        }
        if is_authed:
            info["hostedPackages"] = [
                {"code": p.get("code"), "name": p.get("name"), "version": p.get("version")}
                for p in pkgs
            ]
        body = json.dumps(info, ensure_ascii=False, indent=2).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", body)
        return

    if not is_authed:
        err = json.dumps({"ok": False, "error": "Unauthorized: invalid or missing server token"}, ensure_ascii=False).encode("utf-8")
        await send_http_response(writer, "401 Unauthorized", "application/json; charset=utf-8", err)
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
            await handle_plain_http(method, raw_path, headers, writer, packages_dir, auth_token=auth_token)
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

        await agent.send_json("server.welcome", {"serverVersion": "0.5.0"})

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
                    _, mode, w_pt, h_pt = struct.unpack("!BBHH", data[4:10])
                    jpg_len = len(data) - 16
                    print(f"[投屏帧] {agent.alias or agent.device_id}: {w_pt}x{h_pt}pt mode={mode} jpeg={jpg_len}B")
                continue
            if opcode == 0x1:
                msg = json.loads(data.decode("utf-8"))
                mtype = _sanitize_log_str(msg.get("type"), 64)
                payload = msg.get("payload") or {}
                if mtype == "agent.register":
                    agent.device_id = _sanitize_log_str(payload.get("deviceId") or msg.get("deviceId") or peer, 80)
                    agent.alias = _sanitize_log_str(payload.get("alias") or agent.device_id, 64)
                    agent.info = payload
                    AGENTS[agent.device_id] = agent
                    hp = payload.get("health") or {}
                    print(
                        f"\n✅ [设备上线] {agent.alias} ({agent.device_id}) | "
                        f"{_sanitize_log_str(hp.get('modelName') or payload.get('machine'), 48)} iOS {_sanitize_log_str(payload.get('systemVersion'), 24)} | "
                        f"内存={_sanitize_log_str(hp.get('footprintMB'), 16)}MB 电量={_sanitize_log_str(hp.get('battery'), 16)}% | IP={_sanitize_log_str(payload.get('wifiIP'), 48)}"
                    )
                elif mtype == "agent.heartbeat":
                    hp = payload.get("health") or {}
                    print(
                        f"💓 [心跳] {agent.alias}: 运行中={bool(payload.get('jsRunning'))} "
                        f"内存={_sanitize_log_str(hp.get('footprintMB'), 16)}MB 温度={_sanitize_log_str(hp.get('thermalState'), 24)} 前台={_sanitize_log_str(payload.get('foregroundApp'), 64)}"
                    )
                elif mtype == "log.batch":
                    for item in (payload.get("items") or [])[:200]:
                        print(
                            f"📜 [{agent.alias}] [{_sanitize_log_str(item.get('ts'), 24)}] "
                            f"[{_sanitize_log_str(item.get('level'), 12)}] {_sanitize_log_str(item.get('msg'), 500)}"
                        )
                elif mtype == "human.required":
                    print(f"⚠️ [人工接管请求] {agent.alias}: 原因={_sanitize_log_str(payload.get('reason'), 160)} (输入 `resume` 放行)")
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
        except Exception:
            pass


def is_local_port_listening(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.25):
            return True
    except OSError:
        return False


def ensure_relay_daemon_in_background(relay_port: int = 9101) -> bool:
    """在电脑后台静默启动零弹窗 :9101 无线重开自激活反射守护进程（若已运行则直接返回 True）"""
    if is_local_port_listening(relay_port):
        return True
    creation_flags = 0
    if os.name == "nt":
        creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000) | getattr(
            subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200
        )
    try:
        subprocess.Popen(
            [
                sys.executable,
                str(Path(__file__).resolve()),
                "--relay-only",
                "--relay-port",
                str(relay_port),
                "--quiet",
            ],
            cwd=str(PROJECT_ROOT),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=creation_flags,
            close_fds=True,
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
    print(f" ☁️ iAutoJS v0.5.0 脚本包编号下载 & 云控 & 无线自激活反射服务器已启动！")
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
    ap = argparse.ArgumentParser(description="iAutoJS v0.5.0 脚本包编号下载、云控群控与无线自激活反射服务器")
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
