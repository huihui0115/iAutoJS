#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v0.4.0 自建云控中控服务器最小可运行参考实现 (纯 Python 标准库 asyncio + RFC6455 WebSocket，零第三方依赖！)
用法：
  python tools/cloud_server_demo.py --port 9100
然后在手机端 iAutoJS ->『云控与日志』填入：
  ws://<电脑或服务器IP>:9100/ws/v1/agent
点击『连接云控服务器』，即可在终端实时看到多台手机注册上线、15s 心跳遥测与批量日志，并支持交互式群发指令！
"""

import argparse
import asyncio
import base64
import hashlib
import json
import struct
import time
import uuid
from typing import Any, Dict, Optional

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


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


async def handle_client(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    peer = str(writer.get_extra_info("peername"))
    agent = ConnectedAgent(writer, peer)
    try:
        req_Block = await reader.readuntil(b"\r\n\r\n")
        lines = req_Block.decode("utf-8", errors="replace").split("\r\n")
        headers: Dict[str, str] = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        ws_key = headers.get("sec-websocket-key")
        if not ws_key:
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\niAutoJS Cloud Demo Running\n")
            await writer.drain()
            writer.close()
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

        await agent.send_json("server.welcome", {"serverVersion": "0.4.0"})

        while True:
            frame = await ws_read_frame(reader)
            if frame is None:
                break
            opcode, data = frame
            agent.last_seen = time.time()

            if opcode == 0x8:  # Close
                break
            if opcode == 0x9:  # Ping -> Pong
                await ws_send_frame(writer, 0xA, data)
                continue
            if opcode == 0x2:  # Binary Screen Frame ("IAJS" 16B header + JPEG)
                if len(data) > 16 and data[:4] == b"IAJS":
                    _, mode, w_pt, h_pt = struct.unpack("!BBHH", data[4:10])
                    jpg_len = len(data) - 16
                    print(f"[投屏帧] {agent.alias or agent.device_id}: {w_pt}x{h_pt}pt mode={mode} jpeg={jpg_len}B")
                continue
            if opcode == 0x1:  # Text JSON Envelope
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
                        f"{payload.get('machine')} iOS {payload.get('systemVersion')} | "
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


async def interactive_console() -> None:
    loop = asyncio.get_running_loop()
    print("命令提示: list | eval <JS代码> | stop | resume | wall | wallstop")
    while True:
        line = await loop.run_in_executor(None, sys_input_line)
        if line is None:
            break
        cmd = line.strip()
        if not cmd:
            continue
        if cmd == "list":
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


async def main_async(host: str, port: int) -> None:
    server = await asyncio.start_server(handle_client, host, port)
    print("================================================================")
    print(f" ☁️ iAutoJS v0.4.0 云控中控参考服务器已启动: ws://{host}:{port}/ws/v1/agent")
    print("================================================================")
    asyncio.create_task(interactive_console())
    async with server:
        await server.serve_forever()


def main() -> int:
    ap = argparse.ArgumentParser(description="iAutoJS v0.4.0 零依赖云控服务器参考实现")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=9100)
    args = ap.parse_args()
    try:
        asyncio.run(main_async(args.host, args.port))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
