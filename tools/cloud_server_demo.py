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
import json
import mimetypes
import struct
import time
import urllib.parse
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PROJECT_ROOT = Path(__file__).resolve().parent.parent
PACKAGES_ROOT = PROJECT_ROOT / "server_packages"


class ConnectedAgent:
    def __init__(self, writer: asyncio.StreamWriter, peer: str):
        self.writer = writer
        self.peer = peer
        self.device_id = ""
        self.alias = ""
        self.info: Dict[str, Any] = {}
        self.last_seen = time.time()

    async def send_json(self, msg_type: str, payload: Dict[str, Any], msg_id: Optional[str] = None) -> None:
        env = {
            "v": 1,
            "id": msg_id or str(uuid.uuid4()),
            "type": msg_type,
            "ts": int(time.time() * 1000),
            "payload": payload,
        }
        raw = json.dumps(env, ensure_ascii=False).encode("utf-8")
        await ws_send_frame(self.writer, opcode=0x1, payload=raw)


AGENTS: Dict[str, ConnectedAgent] = {}


async def ws_read_frame(reader: asyncio.StreamReader) -> Optional[tuple[int, bytes]]:
    hdr = await reader.readexactly(2)
    b1, b2 = hdr[0], hdr[1]
    opcode = b1 & 0x0F
    masked = (b2 & 0x80) != 0
    length = b2 & 0x7F
    if length == 126:
        length = struct.unpack("!H", await reader.readexactly(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", await reader.readexactly(8))[0]
    mask_key = await reader.readexactly(4) if masked else b""
    data = bytearray(await reader.readexactly(length))
    if masked:
        for i in range(length):
            data[i] ^= mask_key[i & 3]
    return opcode, bytes(data)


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
        "Access-Control-Allow-Origin: *\r\n"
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
                items.append(json.loads(mf.read_text(encoding="utf-8")))
            except Exception:
                pass
    return items


async def handle_plain_http(
    method: str,
    raw_path: str,
    writer: asyncio.StreamWriter,
    packages_dir: Path,
) -> None:
    parsed_path = urllib.parse.unquote(raw_path.split("?", 1)[0])

    if method == "GET" and parsed_path in ("/", "/status"):
        pkgs = list_hosted_packages(packages_dir)
        info = {
            "ok": True,
            "service": "iAutoJS Package & Cloud Server v0.5.0",
            "onlineDevices": len(AGENTS),
            "hostedPackages": [
                {"code": p.get("code"), "name": p.get("name"), "version": p.get("version")}
                for p in pkgs
            ],
        }
        body = json.dumps(info, ensure_ascii=False, indent=2).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", body)
        return

    if method == "GET" and parsed_path in ("/packages", "/packages/"):
        pkgs = list_hosted_packages(packages_dir)
        body = json.dumps({"ok": True, "packages": pkgs}, ensure_ascii=False, indent=2).encode("utf-8")
        await send_http_response(writer, "200 OK", "application/json; charset=utf-8", body)
        return

    if method == "GET" and parsed_path.startswith("/packages/"):
        rel = parsed_path[len("/packages/") :].strip("/")
        root_resolved = packages_dir.resolve()
        candidate = (root_resolved / rel).resolve()
        if not str(candidate).startswith(str(root_resolved)) or not candidate.is_file():
            err = json.dumps({"ok": False, "error": f"未找到脚本包文件: {rel}"}, ensure_ascii=False).encode("utf-8")
            await send_http_response(writer, "404 Not Found", "application/json; charset=utf-8", err)
            return

        if candidate.suffix == ".json":
            ctype = "application/json; charset=utf-8"
        elif candidate.suffix == ".iaenc":
            ctype = "application/octet-stream"
        else:
            ctype = mimetypes.guess_type(candidate.name)[0] or "application/octet-stream"

        raw_bytes = candidate.read_bytes()
        print(f"📦 [脚本包下载] GET /packages/{rel} ({len(raw_bytes)} bytes)")
        await send_http_response(writer, "200 OK", ctype, raw_bytes)
        return

    await send_http_response(writer, "404 Not Found", "text/plain; charset=utf-8", b"Not Found")


async def handle_client(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    packages_dir: Path,
) -> None:
    peer = str(writer.get_extra_info("peername"))
    agent = ConnectedAgent(writer, peer)
    try:
        req_block = await reader.readuntil(b"\r\n\r\n")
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
            await handle_plain_http(method, raw_path, writer, packages_dir)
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

        while True:
            frame = await ws_read_frame(reader)
            if frame is None:
                break
            opcode, data = frame
            agent.last_seen = time.time()

            if opcode == 0x8:
                break
            if opcode == 0x9:
                await ws_send_frame(writer, 0xA, data)
                continue
            if opcode == 0x2:
                if len(data) > 16 and data[:4] == b"IAJS":
                    _, mode, w_pt, h_pt = struct.unpack("!BBHH", data[4:10])
                    jpg_len = len(data) - 16
                    print(f"[投屏帧] {agent.alias or agent.device_id}: {w_pt}x{h_pt}pt mode={mode} jpeg={jpg_len}B")
                continue
            if opcode == 0x1:
                msg = json.loads(data.decode("utf-8"))
                mtype = msg.get("type")
                payload = msg.get("payload") or {}
                if mtype == "agent.register":
                    agent.device_id = str(payload.get("deviceId") or msg.get("deviceId") or peer)
                    agent.alias = str(payload.get("alias") or agent.device_id)
                    agent.info = payload
                    AGENTS[agent.device_id] = agent
                    hp = payload.get("health") or {}
                    print(
                        f"\n✅ [设备上线] {agent.alias} ({agent.device_id}) | "
                        f"{hp.get('modelName') or payload.get('machine')} iOS {payload.get('systemVersion')} | "
                        f"内存={hp.get('footprintMB')}MB 电量={hp.get('battery')}% | IP={payload.get('wifiIP')}"
                    )
                elif mtype == "agent.heartbeat":
                    hp = payload.get("health") or {}
                    print(
                        f"💓 [心跳] {agent.alias}: 运行中={payload.get('jsRunning')} "
                        f"内存={hp.get('footprintMB')}MB 温度={hp.get('thermalState')} 前台={payload.get('foregroundApp')}"
                    )
                elif mtype == "log.batch":
                    for item in payload.get("items") or []:
                        print(f"📜 [{agent.alias}] [{item.get('ts')}] [{item.get('level')}] {item.get('msg')}")
                elif mtype == "human.required":
                    print(f"⚠️ [人工接管请求] {agent.alias}: 原因={payload.get('reason')} (输入 `resume` 放行)")
                else:
                    print(f"📩 [{agent.alias or peer}] {mtype}: {json.dumps(payload, ensure_ascii=False)[:240]}")
    except (asyncio.IncompleteReadError, ConnectionResetError):
        pass
    except Exception as exc:
        print(f"[连接断开] {peer}: {exc}")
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


async def main_async(host: str, port: int, packages_dir: Path, no_repl: bool = False) -> None:
    packages_dir.mkdir(parents=True, exist_ok=True)
    server = await asyncio.start_server(
        lambda r, w: handle_client(r, w, packages_dir),
        host,
        port,
    )
    pkgs = list_hosted_packages(packages_dir)
    print("==========================================================================")
    print(f" ☁️ iAutoJS v0.5.0 脚本包编号下载 & 云控服务器已启动！")
    print(f" 📦 手机输编号下载地址 : http://<服务器IP>:{port}  (托管目录: {packages_dir}, 现有 {len(pkgs)} 个包)")
    print(f" 🔗 手机群控 WebSocket : ws://<服务器IP>:{port}/ws/v1/agent")
    print("==========================================================================")
    if not no_repl:
        asyncio.create_task(interactive_console(packages_dir))
    async with server:
        await server.serve_forever()


def main() -> int:
    ap = argparse.ArgumentParser(description="iAutoJS v0.5.0 脚本包编号下载与云控群控服务器")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=9100)
    ap.add_argument("--packages-dir", default=str(PACKAGES_ROOT), help="托管打包脚本文件夹的根目录")
    ap.add_argument("--no-repl", action="store_true", help="后台守护模式（不读取交互式 stdin）")
    args = ap.parse_args()
    try:
        asyncio.run(main_async(args.host, args.port, Path(args.packages_dir).resolve(), no_repl=args.no_repl))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
