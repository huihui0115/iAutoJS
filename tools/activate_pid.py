#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS 跨版本 (iOS 15 - 27) Self-Runner PID 授权激活器原型
功能：
  1. iOS 15-16 走 lockdownd；iOS 17-27 自动走免管理员 userspace RSD 隧道
  2. 连接 testmanagerd (DTX)，初始化控制会话与测试会话
  3. 对正在运行的 iAutoJS 进程 PID 调用 _IDE_authorizeTestSessionWithProcessID:
"""

import argparse
import asyncio
import json
import subprocess
import sys
import urllib.request
from typing import cast

from packaging.version import Version
from pymobiledevice3.dtx import NSUUID
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.remote import userspace_tunnel
from pymobiledevice3.services.dvt.testmanaged.dtx_services import (
    XCTestManager_DaemonConnectionInterface,
)
from pymobiledevice3.services.dvt.testmanaged.xctest_types import XCTCapabilities
from pymobiledevice3.services.dvt.testmanaged.xcuitest import (
    ProxyIdeToDaemonService,
    _TestManagerProvider,
)


async def activate(udid: str, pid: int, session_uuid_str: str = "") -> None:
    lockdown = await create_using_usbmux(serial=udid or None)
    try:
        ios_ver = lockdown.product_version
        major = Version(ios_ver).major
        actual_udid = lockdown.udid
        print(f"已连接设备: {actual_udid} | iOS {ios_ver} (major={major})")
    finally:
        await lockdown.close()

    if major >= 17:
        print("正在建立免管理员 userspace RSD 隧道 (iOS 17-27)...")
        provider_conn = await userspace_tunnel.establish_userspace_rsd(serial=actual_udid)
    else:
        print("正在建立传统 lockdownd 连接 (iOS 15-16)...")
        provider_conn = await create_using_usbmux(serial=actual_udid)

    try:
        sid = NSUUID(session_uuid_str) if session_uuid_str else NSUUID.uuid4()
        print(f"目标 PID = {pid} | Session UUID = {str(sid).upper()}")

        ctrl_tm = _TestManagerProvider(provider_conn)
        main_tm = _TestManagerProvider(provider_conn)

        async with ctrl_tm, main_tm:
            ctrl_proxy = ProxyIdeToDaemonService(ctrl_tm)
            main_proxy = ProxyIdeToDaemonService(main_tm)
            async with ctrl_proxy, main_proxy:
                ctrl_daemon = cast(
                    XCTestManager_DaemonConnectionInterface,
                    ctrl_proxy.service.remote_service,
                )
                main_daemon = cast(
                    XCTestManager_DaemonConnectionInterface,
                    main_proxy.service.remote_service,
                )

                print("[1/3] 初始化控制会话 init_ctrl_session...")
                ctrl_res = await ctrl_daemon.init_ctrl_session(major)
                print(f"      结果: {ctrl_res!r}")

                print("[2/3] 初始化测试会话 _IDE_initiateSessionWithIdentifier...")
                if major >= 17:
                    caps = XCTCapabilities({"XCTIssue": 1})
                    main_res = await main_daemon._IDE_initiateSessionWithIdentifier_capabilities_(sid, caps)
                else:
                    main_res = await main_daemon._IDE_initiateSessionWithIdentifier_forClient_atPath_protocolVersion_(
                        sid,
                        "iAutoJS-Activator",
                        "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild",
                        36,
                    )
                print(f"      结果: {main_res!r}")

                print(f"[3/3] 授权目标进程 PID={pid} (_IDE_authorizeTestSessionWithProcessID:)...")
                auth_res = await ctrl_daemon.authorize_test(major, pid)
                print(f"      授权返回: {auth_res!r}")

                if auth_res:
                    print("\n✅ testmanagerd 已成功授予该 PID 测试控制权限！")
                else:
                    print("\n⚠️ testmanagerd 拒绝授权或返回 False。")
    finally:
        await provider_conn.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="iAutoJS PID 授权激活测试工具")
    parser.add_argument("--udid", default="", help="设备 UDID（留空自动选择）")
    parser.add_argument("--pid", type=int, required=True, help="手机端 iAutoJS 进程 PID")
    parser.add_argument("--uuid", default="", help="可选：与手机端共享的 XCTestSessionIdentifier UUID")
    args = parser.parse_args()
    asyncio.run(activate(args.udid, args.pid, args.uuid))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
