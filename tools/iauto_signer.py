#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iAutoJS v1.0.1 Windows 全权限双重签名、苹果 API 自动加机与多机批量装机引擎
核心能力：
1. 自动生成本地私钥与 CSR 证书请求文件 (`certs/iauto_dev.csr`)，无需 Mac 钥匙串；
2. 自动将苹果后台下载的 `development.cer` 与本地私钥合成为标准 `.p12` 证书（也支持现成 `.p12`）；
3. 支持接入苹果官方 App Store Connect API (`.p8` 密钥)：新手机插上 USB 后，全自动注册新 UDID、
   全自动重新签发并下载主程序与 `.TunnelProv` 双描述文件，全程无需打开浏览器登录苹果后台；
4. 未配置 API 密钥时，支持一键扫描 USB 上所有手机 UDID，自动生成苹果后台批量导入文件
   (`certs/new_devices_apple_import.txt`)；
5. 支持单机及 USB 集线器多台 iPhone 批量一键重签、批量安装 `iAutoJS` 单包并批量写入永久脱机自激活凭证！
"""

import argparse
import asyncio
import base64
import datetime
import json
import os
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.serialization import pkcs12
from cryptography.x509.oid import NameOID

PROJECT_ROOT = Path(__file__).resolve().parent.parent
CERTS_DIR = PROJECT_ROOT / "certs"
DIST_DIR = PROJECT_ROOT / "dist"

DEFAULT_KEY_FILE = CERTS_DIR / "iauto_dev.key"
DEFAULT_CSR_FILE = CERTS_DIR / "iauto_dev.csr"
DEFAULT_P12_FILE = CERTS_DIR / "iauto_dev.p12"
DEFAULT_P12_PASS = "123456"
ASC_CONFIG_FILE = CERTS_DIR / "asc_api_config.json"
APPLE_IMPORT_TXT = CERTS_DIR / "new_devices_apple_import.txt"


def ensure_csr_and_key(force_new: bool = False) -> Tuple[Path, Path]:
    """生成 2048-bit RSA 私钥与苹果开发者标准 CSR 文件"""
    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    if DEFAULT_KEY_FILE.is_file() and not force_new:
        private_key = serialization.load_pem_private_key(DEFAULT_KEY_FILE.read_bytes(), password=None)
    else:
        private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        pem_key = private_key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.TraditionalOpenSSL,
            encryption_algorithm=serialization.NoEncryption(),
        )
        DEFAULT_KEY_FILE.write_bytes(pem_key)

    csr = (
        x509.CertificateSigningRequestBuilder()
        .subject_name(
            x509.Name(
                [
                    x509.NameAttribute(NameOID.COUNTRY_NAME, "CN"),
                    x509.NameAttribute(NameOID.COMMON_NAME, "iAutoJS Developer"),
                    x509.NameAttribute(NameOID.EMAIL_ADDRESS, "dev@iautojs.local"),
                ]
            )
        )
        .sign(private_key, hashes.SHA256())
    )
    DEFAULT_CSR_FILE.write_bytes(csr.public_bytes(serialization.Encoding.PEM))
    return DEFAULT_KEY_FILE, DEFAULT_CSR_FILE


def resolve_or_build_p12(p12_pass_hint: str = "") -> Tuple[Path, str]:
    """优先从 .cer + iauto_dev.key 自动合成最新 .p12；若已有现成 .p12 亦可直接使用"""
    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    cer_files = sorted(CERTS_DIR.glob("*.cer"), key=lambda p: p.stat().st_mtime, reverse=True)

    if cer_files and DEFAULT_KEY_FILE.is_file():
        private_key = serialization.load_pem_private_key(DEFAULT_KEY_FILE.read_bytes(), password=None)
        pub_numbers = private_key.public_key().public_numbers()
        for cer_path in cer_files:
            raw = cer_path.read_bytes()
            try:
                cert = (
                    x509.load_pem_x509_certificate(raw)
                    if raw.lstrip().startswith(b"-----")
                    else x509.load_der_x509_certificate(raw)
                )
            except Exception:
                continue
            cert_pub = cert.public_key()
            if not hasattr(cert_pub, "public_numbers") or type(cert_pub) is not type(private_key.public_key()):
                continue
            if cert_pub.public_numbers() == pub_numbers:
                p12_bytes = pkcs12.serialize_key_and_certificates(
                    name=b"iAutoJS Development",
                    key=private_key,
                    cert=cert,
                    cas=None,
                    encryption_algorithm=serialization.BestAvailableEncryption(DEFAULT_P12_PASS.encode("utf-8")),
                )
                DEFAULT_P12_FILE.write_bytes(p12_bytes)
                print(
                    f"      ✓ 已自动将 [{cer_path.name}] 与本地私钥合成为永久证书: "
                    f"{DEFAULT_P12_FILE.name} (密码: {DEFAULT_P12_PASS})"
                )
                return DEFAULT_P12_FILE, DEFAULT_P12_PASS

    p12_files = sorted(CERTS_DIR.glob("*.p12"), key=lambda p: p.stat().st_mtime, reverse=True)
    if not p12_files:
        if cer_files:
            raise RuntimeError(
                f"检测到 {cer_files[0].name}，但公钥与本地 {DEFAULT_KEY_FILE.name} 不匹配！\n"
                f"请使用当前 {DEFAULT_CSR_FILE} 在苹果后台重新创建下载一个 Apple Development `.cer` 证书。"
            )
        raise RuntimeError(
            f"未在 {CERTS_DIR} 找到证书文件！\n"
            f"请将苹果开发者后台下载的 `.cer`（上传 {DEFAULT_CSR_FILE} 生成）或现成的 `.p12` 放入 {CERTS_DIR} 目录。"
        )

    chosen_p12 = p12_files[0]
    raw_p12 = chosen_p12.read_bytes()
    candidates = [p12_pass_hint] if p12_pass_hint else [DEFAULT_P12_PASS, "", "1", "1234", "12345678", "apple"]
    for pwd in candidates:
        try:
            pkcs12.load_key_and_certificates(raw_p12, pwd.encode("utf-8") if pwd else None)
            print(f"      ✓ 已校验加载证书: {chosen_p12.name}")
            return chosen_p12, pwd
        except Exception:
            continue

    raise RuntimeError(f"无法打开证书 {chosen_p12.name}（密码不匹配，请使用 --p12-pass 指定正确密码）")


def parse_mobileprovision_bytes(raw: bytes, source_name: str = "memory.mobileprovision", path: Optional[Path] = None) -> Dict[str, Any]:
    """从字节流解析 .mobileprovision 描述文件元数据与权限声明"""
    start = raw.find(b"<?xml")
    end = raw.find(b"</plist>")
    if start < 0 or end < 0:
        raise RuntimeError(f"无效的描述文件格式: {source_name}")
    xml_bytes = raw[start : end + len(b"</plist>")]
    data = plistlib.loads(xml_bytes)
    ent = data.get("Entitlements") or {}
    app_id_full = str(ent.get("application-identifier") or "")
    team_ids = data.get("TeamIdentifier") or []
    team_id = str(team_ids[0]) if team_ids else str(ent.get("com.apple.developer.team-identifier") or "")
    prefix = f"{team_id}."
    bundle_id = app_id_full[len(prefix) :] if app_id_full.startswith(prefix) else app_id_full
    net_ext = ent.get("com.apple.developer.networking.networkextension") or []
    vpn_api = ent.get("com.apple.developer.networking.vpn.api") or []
    dev_certs_der = [bytes(c) for c in (data.get("DeveloperCertificates") or []) if isinstance(c, (bytes, bytearray))]
    return {
        "path": path,
        "name": str(data.get("Name") or source_name),
        "uuid": str(data.get("UUID") or ""),
        "teamId": team_id,
        "teamName": str(data.get("TeamName") or ""),
        "appIdFull": app_id_full,
        "bundleId": bundle_id,
        "getTaskAllow": bool(ent.get("get-task-allow")),
        "hasPacketTunnel": "packet-tunnel-provider" in net_ext,
        "netExtList": list(net_ext),
        "vpnApiList": list(vpn_api),
        "creationDate": data.get("CreationDate") or datetime.datetime.min,
        "expirationDate": data.get("ExpirationDate") or datetime.datetime.max,
        "provisionedDevices": list(data.get("ProvisionedDevices") or []),
        "provisionsAllDevices": bool(data.get("ProvisionsAllDevices")),
        "developerCerts": dev_certs_der,
    }


def parse_mobileprovision(path: Path) -> Dict[str, Any]:
    return parse_mobileprovision_bytes(path.read_bytes(), source_name=path.name, path=path)


def select_main_and_tunnel_profiles() -> Tuple[Dict[str, Any], Dict[str, Any]]:
    prov_files = list(CERTS_DIR.glob("*.mobileprovision")) + list(CERTS_DIR.glob("*.provisionprofile"))
    if len(prov_files) < 2:
        raise RuntimeError(
            f"在 {CERTS_DIR} 中仅找到 {len(prov_files)} 个 `.mobileprovision` 描述文件！\n"
            "开启单包内置离线自回环需要 **2 个** Development 描述文件：\n"
            "  1) 主程序描述文件 (如 `com.iautojs.runner.8CVMJVH52U`，开启 Network Extensions)\n"
            "  2) 内置回环插件描述文件 (如 `com.iautojs.runner.8CVMJVH52U.TunnelProv`，开启 Network Extensions)\n"
            f"请将两个 `.mobileprovision` 文件一并放入 {CERTS_DIR} 目录（无需改文件名）！"
        )

    parsed_by_bid: Dict[str, Dict[str, Any]] = {}
    for pf in prov_files:
        info = parse_mobileprovision(pf)
        bid = info["bundleId"]
        if "*" in bid:
            continue
        if bid not in parsed_by_bid or info["creationDate"] > parsed_by_bid[bid]["creationDate"]:
            parsed_by_bid[bid] = info

    ext_candidates = [v for k, v in parsed_by_bid.items() if k.endswith(".TunnelProv")]
    if not ext_candidates:
        found_list = ", ".join(parsed_by_bid.keys())
        raise RuntimeError(
            f"未找到以 `.TunnelProv` 结尾的内置回环插件描述文件（当前仅识别到: {found_list}）！\n"
            "请在苹果开发者后台创建一个 Bundle ID 为 `<主程序BundleID>.TunnelProv` 的 App ID（勾选 Network Extensions）并生成下载描述文件。"
        )

    main_prof = None
    ext_prof = None
    for ext in sorted(ext_candidates, key=lambda x: x["creationDate"], reverse=True):
        expected_main_bid = ext["bundleId"][: -len(".TunnelProv")]
        if expected_main_bid in parsed_by_bid:
            main_prof = parsed_by_bid[expected_main_bid]
            ext_prof = ext
            break

    if not main_prof or not ext_prof:
        found_list = ", ".join(parsed_by_bid.keys())
        raise RuntimeError(
            f"主程序与插件描述文件的 Bundle ID 前缀不匹配（当前已识别: {found_list}）！\n"
            "插件 Bundle ID 必须严格等于 `<主程序BundleID>.TunnelProv`。"
        )

    if not main_prof["getTaskAllow"]:
        raise RuntimeError(
            f"❌ 主程序描述文件 [{main_prof['name']}] 的 `get-task-allow` 为 false（选成了分发类型）！\n"
            "请在苹果后台 Profiles 创建时选择 **【iOS App Development】** 开发类型！"
        )
    if not main_prof["hasPacketTunnel"]:
        raise RuntimeError(
            f"❌ 主程序描述文件 [{main_prof['name']}] ({main_prof['bundleId']}) 未包含 `Network Extensions` 权限！\n"
            "请在苹果后台 Identifiers 点开该 ID，勾选 **【Network Extensions】** 保存后，重新编辑下载该描述文件。"
        )
    if not ext_prof["hasPacketTunnel"]:
        raise RuntimeError(
            f"❌ 插件描述文件 [{ext_prof['name']}] ({ext_prof['bundleId']}) 未包含 `Network Extensions` 权限！\n"
            "请在苹果后台 Identifiers 点开该插件 ID，勾选 **【Network Extensions】** 保存后，重新编辑下载该描述文件。"
        )

    now_utc_naive = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    for tag, prof in (("主程序", main_prof), ("内置回环插件", ext_prof)):
        exp = prof["expirationDate"]
        exp_naive = exp.astimezone(datetime.timezone.utc).replace(tzinfo=None) if getattr(exp, "tzinfo", None) else exp
        if exp_naive <= now_utc_naive:
            raise RuntimeError(
                f"❌ {tag}描述文件 [{prof['name']}] 已于 {exp} 过期！请在苹果开发者后台重新生成并下载描述文件。"
            )

    return main_prof, ext_prof


def extract_cert_der_from_p12(p12_path: Path, p12_pass: str) -> bytes:
    """从本地 .p12 提取 X.509 公钥证书 DER 字节并检查有效期"""
    _, cert, _ = pkcs12.load_key_and_certificates(
        p12_path.read_bytes(),
        p12_pass.encode("utf-8") if p12_pass else None,
    )
    if cert is None:
        raise RuntimeError(f"证书文件 {p12_path.name} 中未包含有效的 X.509 证书")
    now_utc_naive = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    not_after = getattr(cert, "not_valid_after_utc", None)
    not_after_naive = not_after.replace(tzinfo=None) if not_after is not None else cert.not_valid_after
    if not_after_naive <= now_utc_naive:
        raise RuntimeError(f"❌ 开发者证书 [{p12_path.name}] 已于 {not_after_naive} 过期！")
    return cert.public_bytes(serialization.Encoding.DER)


def verify_p12_matches_profiles(p12_path: Path, p12_pass: str, main_prof: Dict[str, Any], ext_prof: Dict[str, Any]) -> None:
    """预检 .p12 签名证书是否包含在主程序与插件两份描述文件的 DeveloperCertificates 列表中"""
    cert_der = extract_cert_der_from_p12(p12_path, p12_pass)
    for tag, prof in (("主程序", main_prof), ("内置回环插件", ext_prof)):
        allowed_ders = prof.get("developerCerts") or []
        if allowed_ders and cert_der not in allowed_ders:
            raise RuntimeError(
                f"❌ 当前证书 [{p12_path.name}] 未勾选进{tag}描述文件 [{prof['name']}] 中！\n"
                "请在苹果开发者后台 Profiles 编辑该描述文件，勾选当前开发证书后重新下载放入 certs/ 目录。"
            )


# ==============================================================================
# 苹果官方 App Store Connect API 自动注册新手机 UDID 与自动更新双描述文件引擎
# ==============================================================================

def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def create_asc_es256_jwt(issuer_id: str, key_id: str, p8_bytes: bytes, ttl_sec: int = 900) -> str:
    """使用苹果 .p8 ECDSA P-256 私钥签发符合 RFC 7518 标准的 ES256 JWT (零第三方依赖)"""
    priv_key = serialization.load_pem_private_key(p8_bytes, password=None)
    if not isinstance(priv_key, ec.EllipticCurvePrivateKey):
        raise RuntimeError("指定的 .p8 文件不是有效的苹果 ECDSA (P-256) 私钥！")

    now = int(time.time())
    header = {"alg": "ES256", "kid": key_id.strip(), "typ": "JWT"}
    payload = {
        "iss": issuer_id.strip(),
        "iat": now - 10,
        "exp": now + max(60, min(ttl_sec, 1100)),
        "aud": "appstoreconnect-v1",
    }
    h_b64 = _b64url_encode(json.dumps(header, separators=(",", ":")).encode("utf-8"))
    p_b64 = _b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signing_input = f"{h_b64}.{p_b64}".encode("ascii")

    der_sig = priv_key.sign(signing_input, ec.ECDSA(hashes.SHA256()))
    r, s = decode_dss_signature(der_sig)
    raw_sig = r.to_bytes(32, byteorder="big") + s.to_bytes(32, byteorder="big")
    return f"{h_b64}.{p_b64}.{_b64url_encode(raw_sig)}"


def _detect_local_proxy_url() -> Optional[str]:
    """检测环境变量或本机常用代理端口 (如 127.0.0.1:7897)，保障国内网络直通苹果 API"""
    for env_key in ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"):
        val = os.environ.get(env_key, "").strip()
        if val:
            return val
    for port in (7897, 7890, 10809):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                return f"http://127.0.0.1:{port}"
        except OSError:
            continue
    return None


class AppStoreConnectClient:
    """苹果官方 App Store Connect REST API v1 客户端"""

    BASE_URL = "https://api.appstoreconnect.apple.com/v1"

    def __init__(self, issuer_id: str, key_id: str, p8_path: Path, proxy_url: str = "") -> None:
        self.issuer_id = issuer_id.strip()
        self.key_id = key_id.strip()
        self.p8_path = p8_path
        self.p8_bytes = p8_path.read_bytes()
        self.proxy_url = proxy_url.strip()
        self._cached_token = ""
        self._token_expire_ts = 0.0

    @classmethod
    def load_from_certs_dir(cls) -> Optional["AppStoreConnectClient"]:
        if not ASC_CONFIG_FILE.is_file():
            return None
        try:
            cfg = json.loads(ASC_CONFIG_FILE.read_text(encoding="utf-8"))
            issuer_id = str(cfg.get("issuer_id") or "").strip()
            key_id = str(cfg.get("key_id") or "").strip()
            p8_rel = str(cfg.get("p8_file") or "").strip()
            proxy_url = str(cfg.get("proxy_url") or "").strip()
            if not issuer_id or not key_id or not p8_rel:
                return None
            p8_path = Path(p8_rel)
            if not p8_path.is_absolute():
                p8_path = (CERTS_DIR / p8_rel).resolve()
            if not p8_path.is_file():
                return None
            return cls(issuer_id=issuer_id, key_id=key_id, p8_path=p8_path, proxy_url=proxy_url)
        except Exception:
            return None

    def _bearer_token(self) -> str:
        now = time.time()
        if not self._cached_token or now >= self._token_expire_ts:
            self._cached_token = create_asc_es256_jwt(self.issuer_id, self.key_id, self.p8_bytes, ttl_sec=900)
            self._token_expire_ts = now + 720
        return self._cached_token

    def _request(self, method: str, path_or_url: str, body: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        url = path_or_url if path_or_url.startswith("http") else f"{self.BASE_URL}{path_or_url}"
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {
            "Authorization": f"Bearer {self._bearer_token()}",
            "Accept": "application/json",
        }
        if data is not None:
            headers["Content-Type"] = "application/json"

        # 构建尝试序列：若显式配了代理则优先代理，否则先直连、超时再自动回退本地代理
        proxy_candidates: List[Optional[str]] = []
        auto_proxy = self.proxy_url or _detect_local_proxy_url()
        if self.proxy_url:
            proxy_candidates = [self.proxy_url, None]
        elif os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy"):
            proxy_candidates = [auto_proxy, None]
        else:
            proxy_candidates = [None] + ([auto_proxy] if auto_proxy else [])

        last_err: Optional[Exception] = None
        for p_url in proxy_candidates:
            try:
                if p_url:
                    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": p_url, "https": p_url}))
                else:
                    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                req = urllib.request.Request(url, data=data, headers=headers, method=method.upper())
                with opener.open(req, timeout=15) as resp:
                    raw = resp.read()
                    return json.loads(raw.decode("utf-8")) if raw else {}
            except urllib.error.HTTPError as http_err:
                err_body = ""
                try:
                    err_body = http_err.read().decode("utf-8", errors="replace")
                    err_json = json.loads(err_body)
                    details = "; ".join(
                        f"{e.get('title', '')}: {e.get('detail', '')}" for e in (err_json.get("errors") or [])
                    )
                    if details:
                        err_body = details
                except Exception:
                    pass
                raise RuntimeError(f"苹果 API 返回 HTTP {http_err.code}: {err_body or http_err.reason}") from None
            except Exception as exc:
                last_err = exc
                continue
        raise RuntimeError(f"连接苹果 App Store Connect API 失败: {last_err}")

    def _get_all_pages(self, path: str) -> List[Dict[str, Any]]:
        items: List[Dict[str, Any]] = []
        next_url: Optional[str] = path
        while next_url:
            resp = self._request("GET", next_url)
            items.extend(resp.get("data") or [])
            next_url = (resp.get("links") or {}).get("next")
        return items

    def list_ios_devices(self) -> List[Dict[str, Any]]:
        all_devs = self._get_all_pages("/devices?limit=200")
        return [
            d for d in all_devs
            if (d.get("attributes") or {}).get("platform") == "IOS"
        ]

    def register_ios_device(self, udid: str, name: str) -> Dict[str, Any]:
        clean_name = re.sub(r"[^\w\s\-\.\(\)\u4e00-\u9fff]", " ", name).strip()
        if not clean_name:
            clean_name = f"iAutoJS-iPhone-{udid[-6:]}"
        clean_name = clean_name[:48]
        payload = {
            "data": {
                "type": "devices",
                "attributes": {
                    "name": clean_name,
                    "platform": "IOS",
                    "udid": udid,
                },
            }
        }
        resp = self._request("POST", "/devices", payload)
        return resp.get("data") or {}

    def enable_ios_device(self, device_api_id: str, name: str) -> None:
        payload = {
            "data": {
                "type": "devices",
                "id": device_api_id,
                "attributes": {
                    "name": name[:48],
                    "status": "ENABLED",
                },
            }
        }
        self._request("PATCH", f"/devices/{device_api_id}", payload)

    def find_matching_certificate_id(self, local_cert_der: bytes) -> str:
        certs = self._get_all_pages("/certificates?limit=200")
        for c in certs:
            b64_content = (c.get("attributes") or {}).get("certificateContent") or ""
            if not b64_content:
                continue
            try:
                der = base64.b64decode(b64_content)
                if der == local_cert_der:
                    return str(c["id"])
            except Exception:
                continue
        raise RuntimeError(
            "未在苹果后台 Certificates 列表中找到与本地 iauto_dev.p12 匹配的开发证书！\n"
            "请确认所配 API Key 属于当前开发者账号团队。"
        )

    def find_bundle_api_id(self, identifier: str) -> str:
        bids = self._get_all_pages("/bundleIds?limit=200")
        for b in bids:
            if (b.get("attributes") or {}).get("identifier") == identifier:
                return str(b["id"])
        raise RuntimeError(f"未在苹果后台 Identifiers 中找到 Bundle ID: {identifier}")

    def create_development_profile(
        self,
        profile_name: str,
        bundle_api_id: str,
        cert_api_id: str,
        device_api_ids: List[str],
    ) -> Tuple[str, bytes]:
        payload = {
            "data": {
                "type": "profiles",
                "attributes": {
                    "name": profile_name,
                    "profileType": "IOS_APP_DEVELOPMENT",
                },
                "relationships": {
                    "bundleId": {
                        "data": {"type": "bundleIds", "id": bundle_api_id},
                    },
                    "certificates": {
                        "data": [{"type": "certificates", "id": cert_api_id}],
                    },
                    "devices": {
                        "data": [{"type": "devices", "id": did} for did in device_api_ids],
                    },
                },
            }
        }
        resp = self._request("POST", "/profiles", payload)
        data = resp.get("data") or {}
        prof_id = str(data.get("id") or "")
        b64_prof = (data.get("attributes") or {}).get("profileContent") or ""
        if not b64_prof:
            raise RuntimeError(f"苹果后台返回的描述文件 [{profile_name}] 内容为空")
        return prof_id, base64.b64decode(b64_prof)

    def cleanup_old_auto_profiles(self, prefix: str, keep_id: str) -> None:
        try:
            profs = self._get_all_pages("/profiles?limit=200")
            for p in profs:
                pid = str(p.get("id") or "")
                pname = str((p.get("attributes") or {}).get("name") or "")
                if pid and pid != keep_id and pname.startswith(prefix):
                    try:
                        self._request("DELETE", f"/profiles/{pid}")
                    except Exception:
                        pass
        except Exception:
            pass


def auto_sync_new_devices_via_apple_api(
    asc: AppStoreConnectClient,
    missing_devices: List[Dict[str, str]],
    p12_path: Path,
    p12_pass: str,
    main_prof: Dict[str, Any],
    ext_prof: Dict[str, Any],
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """通过苹果官方 API 自动注册新手机 UDID 并重新生成下载双通道描述文件"""
    print("\n   🍎 检测到已配置苹果后台 API 密钥，正在全自动免网页注册新手机并更新描述文件...")
    local_cert_der = extract_cert_der_from_p12(p12_path, p12_pass)

    ios_devs = asc.list_ios_devices()
    by_udid: Dict[str, Dict[str, Any]] = {
        str((d.get("attributes") or {}).get("udid") or "").lower(): d for d in ios_devs
    }

    for dev in missing_devices:
        udid = dev["udid"]
        label = f"{dev.get('name') or 'iPhone'} ({dev.get('model') or 'iOS'})"
        existed = by_udid.get(udid.lower())
        if not existed:
            reg_name = f"{dev.get('name') or 'iAutoJS'}-{udid[-6:]}"
            created = asc.register_ios_device(udid=udid, name=reg_name)
            by_udid[udid.lower()] = created
            print(f"      ✓ 已自动向苹果后台注册新手机: {label} | UDID: {udid}")
        else:
            status = str((existed.get("attributes") or {}).get("status") or "")
            if status != "ENABLED":
                asc.enable_ios_device(str(existed["id"]), str((existed.get("attributes") or {}).get("name") or "iPhone"))
                print(f"      ✓ 已在苹果后台重新启用设备: {label} | UDID: {udid}")
            else:
                print(f"      ✓ 设备已在苹果后台名册中，将直接同步进新描述文件: {label} | UDID: {udid}")

    refreshed_devs = asc.list_ios_devices()
    enabled_ids = [
        str(d["id"])
        for d in refreshed_devs
        if (d.get("attributes") or {}).get("status") == "ENABLED"
    ]
    print(f"      ℹ️ 当前苹果开发者账号已启用 iPhone 数量: {len(enabled_ids)} / 100 台")
    if not enabled_ids:
        raise RuntimeError("苹果后台当前没有任何处于 ENABLED 状态的 iOS 设备！")

    cert_api_id = asc.find_matching_certificate_id(local_cert_der)
    main_bid_id = asc.find_bundle_api_id(main_prof["bundleId"])
    ext_bid_id = asc.find_bundle_api_id(ext_prof["bundleId"])

    ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    new_main_name = f"iauto_main_auto_{ts}"
    new_ext_name = f"iauto_tunnel_auto_{ts}"

    main_prof_id, new_main_bytes = asc.create_development_profile(
        profile_name=new_main_name,
        bundle_api_id=main_bid_id,
        cert_api_id=cert_api_id,
        device_api_ids=enabled_ids,
    )
    ext_prof_id, new_ext_bytes = asc.create_development_profile(
        profile_name=new_ext_name,
        bundle_api_id=ext_bid_id,
        cert_api_id=cert_api_id,
        device_api_ids=enabled_ids,
    )

    # 写入磁盘前严格校验新描述文件权限，确保 get-task-allow 与 PacketTunnel 完好无损
    parsed_new_main = parse_mobileprovision_bytes(new_main_bytes, source_name="iauto_main.mobileprovision")
    parsed_new_ext = parse_mobileprovision_bytes(new_ext_bytes, source_name="iauto_tunnel.mobileprovision")
    if not parsed_new_main["getTaskAllow"] or not parsed_new_main["hasPacketTunnel"] or not parsed_new_ext["hasPacketTunnel"]:
        raise RuntimeError(
            "新生成的描述文件缺少 get-task-allow 或 PacketTunnel 权限，已取消覆盖本地旧描述文件！"
        )

    # 先写入新描述文件校验通过后再归档旧文件，防止中途写入失败掏空 certs/
    main_tmp = CERTS_DIR / f".iauto_main_{ts}.tmp"
    ext_tmp = CERTS_DIR / f".iauto_tunnel_{ts}.tmp"
    main_tmp.write_bytes(new_main_bytes)
    ext_tmp.write_bytes(new_ext_bytes)

    backup_dir = CERTS_DIR / "backup"
    backup_dir.mkdir(parents=True, exist_ok=True)
    for pf in list(CERTS_DIR.glob("*.mobileprovision")) + list(CERTS_DIR.glob("*.provisionprofile")):
        try:
            info = parse_mobileprovision(pf)
            if info["bundleId"] in (main_prof["bundleId"], ext_prof["bundleId"]):
                shutil.move(str(pf), str(backup_dir / f"{pf.stem}_{ts}{pf.suffix}"))
        except Exception:
            continue

    main_tmp.replace(CERTS_DIR / "iauto_main.mobileprovision")
    ext_tmp.replace(CERTS_DIR / "iauto_tunnel.mobileprovision")

    asc.cleanup_old_auto_profiles("iauto_main_auto_", keep_id=main_prof_id)
    asc.cleanup_old_auto_profiles("iauto_tunnel_auto_", keep_id=ext_prof_id)

    print(f"      ✓ 已自动更新本地双描述文件 (共覆盖授权 {len(parsed_new_main['provisionedDevices'])} 台设备)！\n")
    return select_main_and_tunnel_profiles()


# ==============================================================================
# USB 多机扫描、批量导入清单导出与苹果 API 配置向导
# ==============================================================================

async def scan_connected_usb_iphones() -> List[Dict[str, str]]:
    """扫描当前电脑 USB 上连接的所有 iPhone 及其详细型号/系统版本/UDID"""
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.usbmux import list_devices

    devs = await list_devices()
    usb_devs = [d for d in devs if d.is_usb]
    target_list = usb_devs if usb_devs else devs

    seen = set()
    results: List[Dict[str, str]] = []
    for d in target_list:
        udid = str(d.serial).strip()
        if not udid or udid in seen:
            continue
        seen.add(udid)
        name = "iPhone"
        model = "iOS"
        ios_ver = ""
        paired = "yes"
        try:
            async with await create_using_usbmux(serial=udid, autopair=True) as lockdown:
                vals = lockdown.all_values or {}
                name = str(vals.get("DeviceName") or "iPhone")
                model = str(vals.get("ProductType") or "iPhone")
                ios_ver = str(vals.get("ProductVersion") or "")
        except Exception as exc:
            paired = f"需解锁并在手机屏幕点【信任】({exc})"
        results.append(
            {
                "udid": udid,
                "name": name,
                "model": model,
                "iosVersion": ios_ver,
                "trustStatus": paired,
            }
        )
    return results


def export_apple_bulk_register_txt(devices: List[Dict[str, str]]) -> Path:
    """导出苹果开发者后台官方支持的 Register Multiple Devices (.txt) 批量上传文件"""
    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    lines = ["Device ID\tDevice Name\tDevice Platform"]
    for idx, d in enumerate(devices, start=1):
        udid = d["udid"]
        raw_name = re.sub(r"[^\w\s\-\.]", " ", d.get("name") or "iPhone").strip() or f"iPhone_{idx}"
        safe_name = f"{raw_name}_{udid[-6:]}"[:48]
        lines.append(f"{udid}\t{safe_name}\tios")
    APPLE_IMPORT_TXT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return APPLE_IMPORT_TXT


async def cmd_list_usb_devices() -> int:
    print("========================================================")
    print("   📱 iAutoJS v1.0.1 已连接 USB 手机 UDID 扫描与授权核对")
    print("========================================================")
    provisioned_set = set()
    try:
        main_prof, ext_prof = select_main_and_tunnel_profiles()
        common_devs = set(main_prof["provisionedDevices"]) & set(ext_prof["provisionedDevices"])
        provisioned_set = {u.lower() for u in common_devs}
        print(f"当前本地证书描述文件已包含设备总数: {len(common_devs)} 台\n")
    except Exception as exc:
        print(f"(提示: 暂未读取到完整双描述文件: {exc})\n")

    usb_list = await scan_connected_usb_iphones()
    if not usb_list:
        print("❌ 当前未检测到任何通过 USB 连接的 iPhone！请插好数据线并在手机上点击【信任】。")
        return 1

    missing: List[Dict[str, str]] = []
    for i, dev in enumerate(usb_list, start=1):
        in_cert = dev["udid"].lower() in provisioned_set
        badge = "✅ 已在证书内 (可直接装)" if in_cert else "🆕 新手机 (待加入证书)"
        if not in_cert:
            missing.append(dev)
        ver_str = f"iOS {dev['iosVersion']}" if dev["iosVersion"] else dev["trustStatus"]
        print(f"  [{i}] {dev['name']} ({dev['model']} | {ver_str})")
        print(f"      UDID : {dev['udid']}")
        print(f"      状态 : {badge}\n")

    if missing:
        txt_path = export_apple_bulk_register_txt(missing)
        print(f"📄 已自动为 {len(missing)} 台新手机生成苹果后台批量导入文件:")
        print(f"   {txt_path}")
        if AppStoreConnectClient.load_from_certs_dir() is not None:
            print("🍎 你已配置苹果后台 API 密钥！直接运行选项 [5] 即可全自动注册这些新手机并一键签名安装！")
        else:
            print("💡 提示: 你可以在菜单按 [7] 配置一次苹果后台 API 密钥 (.p8)，以后插新手机全自动注册免开网页；")
            print("         或者在苹果后台 Devices -> (+) -> Register Multiple Devices 直接上传上面生成的 txt 文件。")
    else:
        print("🎉 当前连接的所有手机均已在证书授权名单内，按 [5] 即可一键批量安装并激活！")
    return 0


def cmd_setup_apple_api() -> int:
    print("========================================================")
    print("   🍎 配置苹果官方 App Store Connect API (新手机免网页自动加 UDID)")
    print("========================================================")
    print("只需在苹果网页后台创建一次 API 密钥，以后插任意新手机（最多 100 台）全自动加 UDID + 重签安装：\n")
    print("  第 1 步: 打开 https://appstoreconnect.apple.com/access/integrations/api")
    print("          (如提示权限或跳转，用你的付费开发者 Apple ID 登录，进入『用户和访问 -> 整合 -> App Store Connect API』)")
    print("  第 2 步: 点击 (+) 生成密钥，名称填 iAutoJS，访问权限选【Admin (管理)】或【Developer】")
    print(f"  第 3 步: 下载 `AuthKey_XXXXXX.p8` 文件并放入本目录: {CERTS_DIR}\n")

    CERTS_DIR.mkdir(parents=True, exist_ok=True)
    existing_cfg: Dict[str, Any] = {}
    if ASC_CONFIG_FILE.is_file():
        try:
            existing_cfg = json.loads(ASC_CONFIG_FILE.read_text(encoding="utf-8"))
        except Exception:
            pass

    p8_candidates = sorted(CERTS_DIR.glob("*.p8"), key=lambda p: p.stat().st_mtime, reverse=True)
    default_p8_name = existing_cfg.get("p8_file") or (p8_candidates[0].name if p8_candidates else "")
    auto_key_id = existing_cfg.get("key_id") or ""
    if not auto_key_id and p8_candidates:
        m = re.search(r"AuthKey_([A-Z0-9]{8,14})\.p8", p8_candidates[0].name, re.IGNORECASE)
        if m:
            auto_key_id = m.group(1).upper()

    if p8_candidates:
        print(f"✓ 已在 certs/ 目录自动发现密钥文件: {p8_candidates[0].name}")
    else:
        print(f"⚠️ 当前 {CERTS_DIR} 下暂未发现 .p8 文件，请先放入后再继续（或输入 .p8 文件完整路径）。")

    p8_input = input(f"请输入 .p8 文件名或路径 [直接回车默认 {default_p8_name or '必填'}]: ").strip().strip('"')
    p8_val = p8_input or default_p8_name
    if not p8_val:
        print("❌ 未提供 .p8 私钥文件，已取消配置。")
        return 1
    p8_path = Path(p8_val)
    if not p8_path.is_absolute():
        p8_path = (CERTS_DIR / p8_val).resolve()
    if not p8_path.is_file():
        print(f"❌ 找不到文件: {p8_path}")
        return 1

    if not auto_key_id:
        m = re.search(r"AuthKey_([A-Z0-9]{8,14})\.p8", p8_path.name, re.IGNORECASE)
        if m:
            auto_key_id = m.group(1).upper()

    key_id_in = input(f"请输入网页上的 密钥 ID (Key ID) [直接回车默认 {auto_key_id or '必填'}]: ").strip()
    key_id = (key_id_in or auto_key_id).strip()
    if not key_id:
        print("❌ Key ID 不能为空。")
        return 1

    def_issuer = str(existing_cfg.get("issuer_id") or "")
    issuer_in = input(f"请输入网页顶部的 Issuer ID (UUID格式) [直接回车默认 {def_issuer or '必填'}]: ").strip()
    issuer_id = (issuer_in or def_issuer).strip()
    if not issuer_id:
        print("❌ Issuer ID 不能为空。")
        return 1

    print("\n正在连接苹果官方 API 验证密钥有效性与设备名额...")
    client = AppStoreConnectClient(issuer_id=issuer_id, key_id=key_id, p8_path=p8_path)
    ios_devs = client.list_ios_devices()
    enabled_cnt = sum(1 for d in ios_devs if (d.get("attributes") or {}).get("status") == "ENABLED")

    # 如果 .p8 在外部路径，自动拷入 certs/ 统一安全保管
    if p8_path.parent.resolve() != CERTS_DIR.resolve():
        dest_p8 = CERTS_DIR / p8_path.name
        shutil.copy2(p8_path, dest_p8)
        saved_p8_ref = dest_p8.name
    else:
        saved_p8_ref = p8_path.name

    save_obj = {
        "issuer_id": issuer_id,
        "key_id": key_id,
        "p8_file": saved_p8_ref,
        "updated_at": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    ASC_CONFIG_FILE.write_text(json.dumps(save_obj, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"🎉 验证通过并已保存至 {ASC_CONFIG_FILE}！")
    print(f"📱 当前开发者账号已绑定 iPhone 数量: {enabled_cnt} / 100 台。")
    print("⚡ 从现在起，任何新手机插上电脑直接按 [5]，即可全自动注册 UDID + 自动更新描述文件 + 自动签名安装激活！")
    return 0


# ==============================================================================
# zsign 双层原生权限签名与多机批量安装激活流水线
# ==============================================================================

def locate_zsign() -> Path:
    candidates = [
        DIST_DIR / "zsign" / "zsign.exe",
        DIST_DIR / "zsign.exe",
        PROJECT_ROOT / "tools" / "zsign.exe",
    ]
    for p in DIST_DIR.glob("zsign/**/zsign.exe"):
        candidates.append(p)
    for c in candidates:
        if c.is_file():
            return c
    which = shutil.which("zsign")
    if which:
        return Path(which)
    raise RuntimeError("未找到 zsign.exe 签名引擎，请确认 dist/zsign/zsign.exe 存在。")


def sign_full_permission_ipa(
    unsigned_ipa: Path,
    output_ipa: Path,
    p12_path: Path,
    p12_pass: str,
    main_prof: Dict[str, Any],
    ext_prof: Dict[str, Any],
) -> Path:
    zsign_bin = locate_zsign()
    if not unsigned_ipa.is_file():
        raise RuntimeError(f"未找到待签名的原包: {unsigned_ipa}")

    output_ipa.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = output_ipa.with_name(f".{output_ipa.stem}.{os.getpid()}.tmp.ipa")
    if tmp_out.exists():
        tmp_out.unlink()

    cmd = [
        str(zsign_bin),
        "-k", str(p12_path),
        "-p", p12_pass,
        "-m", str(main_prof["path"]),
        "-m", str(ext_prof["path"]),
        "-b", main_prof["bundleId"],
        "-f",
        "-z", "6",
        "-o", str(tmp_out),
        str(unsigned_ipa),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if res.returncode != 0 or not tmp_out.is_file():
        if tmp_out.exists():
            tmp_out.unlink()
        raise RuntimeError(f"zsign 签名失败:\n{res.stdout}\n{res.stderr}")
    # Windows 下 Defender 实时扫描刚生成的 IPA 可能短暂持锁几十毫秒，执行退避重试并在极端占用时使用备用输出路径
    last_replace_err: Optional[Exception] = None
    for attempt in range(8):
        try:
            if output_ipa.exists():
                try:
                    os.chmod(output_ipa, 0o666)
                except Exception:
                    pass
            tmp_out.replace(output_ipa)
            return output_ipa
        except PermissionError as exc:
            last_replace_err = exc
            time.sleep(0.2 * (attempt + 1))
    fallback_ipa = output_ipa.with_name(f"{output_ipa.stem}-{os.getpid()}.ipa")
    tmp_out.replace(fallback_ipa)
    return fallback_ipa


async def sign_install_and_activate(
    unsigned_ipa: Path,
    output_ipa: Path,
    p12_pass: str = "",
    sign_only: bool = False,
    target_udid: str = "",
) -> int:
    print("========================================================")
    print("   🔐 iAutoJS v1.0.1 全权限单包签名 & 多机批量装机激活引擎")
    print("========================================================")
    ensure_csr_and_key(force_new=False)

    print("[1/4] 正在校验开发者证书与双通道描述文件权限...")
    p12_path, real_pass = resolve_or_build_p12(p12_pass)
    main_prof, ext_prof = select_main_and_tunnel_profiles()
    verify_p12_matches_profiles(p12_path, real_pass, main_prof, ext_prof)

    usb_devices: List[Dict[str, str]] = []
    if not sign_only:
        usb_devices = await scan_connected_usb_iphones()
        if target_udid:
            usb_devices = [d for d in usb_devices if d["udid"].lower() == target_udid.lower()]
        if not usb_devices:
            print("      ⚠️ 当前未检测到 USB 连接的 iPhone，将先为您签出最新 IPA 备用。")
        else:
            # 检查是否有新插上的手机尚未加入当前描述文件
            if not main_prof.get("provisionsAllDevices"):
                allowed_main = {u.lower() for u in (main_prof.get("provisionedDevices") or [])}
                allowed_ext = {u.lower() for u in (ext_prof.get("provisionedDevices") or [])}
                missing_devs = [
                    d for d in usb_devices
                    if d["udid"].lower() not in allowed_main or d["udid"].lower() not in allowed_ext
                ]
                if missing_devs:
                    asc_client = AppStoreConnectClient.load_from_certs_dir()
                    if asc_client is not None:
                        main_prof, ext_prof = auto_sync_new_devices_via_apple_api(
                            asc=asc_client,
                            missing_devices=missing_devs,
                            p12_path=p12_path,
                            p12_pass=real_pass,
                            main_prof=main_prof,
                            ext_prof=ext_prof,
                        )
                        verify_p12_matches_profiles(p12_path, real_pass, main_prof, ext_prof)
                    else:
                        txt_path = export_apple_bulk_register_txt(missing_devs)
                        missing_lines = "\n".join(f"  - {d['name']} ({d['model']}): {d['udid']}" for d in missing_devs)
                        raise RuntimeError(
                            f"❌ 检测到 {len(missing_devs)} 台新连接的手机 UDID 尚未加入证书描述文件：\n"
                            f"{missing_lines}\n\n"
                            f"📄 已为您自动生成苹果后台一键批量导入文件：{txt_path}\n"
                            "👉 解决方式 A（推荐，一劳永逸）：在助手菜单按 [7] 配置一次苹果后台 `.p8` API 密钥，以后插新手机全自动注册重签！\n"
                            "👉 解决方式 B（手动添加）：在苹果后台 Devices 上传该 txt 文件，并在两个 Profiles 中勾选新手机后重新下载到 certs/ 目录。"
                        )

    dev_cnt = len(main_prof.get("provisionedDevices") or [])
    print(f"      ✓ 主包描述文件: {main_prof['bundleId']} (已授权 {dev_cnt} 台设备, 有效期至 {main_prof['expirationDate']})")
    print(f"      ✓ 插件描述文件: {ext_prof['bundleId']} (PacketTunnel=True, get-task-allow=True)")

    print("[2/4] 正在执行双层原生权限签名 (主程序 + 内置 10.7.0.1 瞬时自回环扩展)...")
    signed_path = sign_full_permission_ipa(unsigned_ipa, output_ipa, p12_path, real_pass, main_prof, ext_prof)
    size_mb = signed_path.stat().st_size / (1024 * 1024)
    print(f"      ✓ 签名打包成功: {signed_path} ({size_mb:.2f} MB)")

    if sign_only:
        return 0
    if not usb_devices:
        raise RuntimeError(f"未检测到 USB 连接的 iPhone！已生成签好名的 IPA: {signed_path}，请插线后重试。")

    from oneclick_activator import activate_pipeline

    total = len(usb_devices)
    print(f"[3/4] 正在向 {total} 台 USB 连接的 iPhone 批量安装并写入永久脱机自激活凭证...")
    summary: List[Tuple[str, str, bool, str]] = []

    for idx, dev in enumerate(usb_devices, start=1):
        udid = dev["udid"]
        title = f"{dev['name']} ({dev['model']} | {udid})"
        print(f"\n   ───▶ [{idx}/{total}] 正在处理: {title} ───")
        # 覆盖安装前仅对 iOS 17+ 设备经 RSD 终止残留主程序与 TunnelProv 扩展进程（iOS 15/16 老机型跳过避免无意义超时）
        dev_ver_raw = str(dev.get("iosVersion") or "").split(".")[0]
        is_ios17_plus = dev_ver_raw.isdigit() and int(dev_ver_raw) >= 17
        if is_ios17_plus:
            try:
                import oneclick_activator as _oa
                from pymobiledevice3.services.dvt.instruments.device_info import DeviceInfo
                from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
                from pymobiledevice3.services.dvt.instruments.process_control import ProcessControl

                rsd = await _oa.userspace_tunnel.establish_userspace_rsd(serial=udid)
                async with rsd:
                    async with DvtProvider(rsd) as dvt:
                        async with DeviceInfo(dvt) as di:
                            procs = await di.proclist()
                            stale_targets = [
                                p for p in procs
                                if "iautojs" in str(p.get("name", "")).lower()
                                or "tunnelprov" in str(p.get("name", "")).lower()
                                or "iautojs.app" in str(p.get("realAppName", "")).lower()
                            ]
                        if stale_targets:
                            async with ProcessControl(dvt) as pc:
                                for st in stale_targets:
                                    try:
                                        await pc.kill(int(st["pid"]))
                                    except Exception:
                                        pass
                            await asyncio.sleep(0.6)
            except Exception:
                pass

        try:
            from pymobiledevice3.lockdown import create_using_usbmux
            from pymobiledevice3.services.installation_proxy import InstallationProxyService

            async with await create_using_usbmux(serial=udid) as ld:
                await InstallationProxyService(lockdown=ld).install_from_local(signed_path)
        except Exception as inst_exc:
            err_msg = str(inst_exc).strip()
            print(f"      ❌ 安装 IPA 失败: {err_msg}")
            summary.append((title, udid, False, f"安装失败: {err_msg[:80]}"))
            continue
        print("      ✓ 全权限 iAutoJS 单包已成功安装至手机！")

        print(f"      ⚡ [4/4] 正在自动激活并写入 4G/5G 离线自激活凭证 (端口 {18900 + idx - 1})...\n")
        try:
            rc = await activate_pipeline(
                udid=udid,
                bundle_id=main_prof["bundleId"],
                local_port=18900 + idx - 1,
                keep_usb_studio=False,
            )
            if rc == 0:
                summary.append((title, udid, True, "安装 + 永久脱机自激活成功"))
            else:
                print(f"      ❌ 激活未通过 (返回码 {rc})")
                summary.append((title, udid, False, f"激活返回码 {rc}"))
        except Exception as act_exc:
            print(f"      ❌ 激活未通过: {act_exc}")
            summary.append((title, udid, False, f"激活异常: {act_exc}"))

    if total > 1:
        print("\n========================================================")
        print(f"   📊 多机批量装机与脱机自激活汇总 ({sum(1 for x in summary if x[2])}/{total} 台成功)")
        print("========================================================")
        for title, _, ok, msg in summary:
            icon = "✅" if ok else "❌"
            print(f"  {icon} {title} -> {msg}")

    return 0 if all(x[2] for x in summary) else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="iAutoJS v1.0.1 Windows 全权限双重签名、苹果 API 自动加机与批量安装激活工具")
    ap.add_argument("--gen-csr", action="store_true", help="仅在 certs/ 目录生成苹果开发者 CSR 请求文件与本地私钥")
    ap.add_argument("--force-new-key", action="store_true", help="强制重新生成新私钥与 CSR")
    ap.add_argument("--list-devices", action="store_true", help="扫描所有 USB 手机 UDID 并核对证书授权状态、导出批量注册文件")
    ap.add_argument("--setup-apple-api", action="store_true", help="交互式配置苹果官方 App Store Connect API (.p8)，开启插新手机全自动加 UDID")
    ap.add_argument("--udid", default="", help="仅安装激活指定 UDID 的手机（默认处理当前 USB 连接的所有 iPhone）")
    ap.add_argument("--ipa", default=str(DIST_DIR / "iAutoJS-unsigned.ipa"), help="待签名的未签名 IPA 路径")
    ap.add_argument("--out", default=str(DIST_DIR / "iAutoJS-signed.ipa"), help="签名后输出的 IPA 路径")
    ap.add_argument("--p12-pass", default="", help="指定 .p12 密码（若用本工具 .cer 自动合成则无需填写）")
    ap.add_argument("--sign-only", action="store_true", help="仅签名生成 IPA，不执行 USB 安装与激活")
    args = ap.parse_args()

    try:
        if args.gen_csr:
            key_path, csr_path = ensure_csr_and_key(force_new=args.force_new_key)
            print(f"✓ 已生成私钥: {key_path}")
            print(f"✓ 已生成 CSR : {csr_path}")
            return 0
        if args.list_devices:
            return asyncio.run(cmd_list_usb_devices())
        if args.setup_apple_api:
            return cmd_setup_apple_api()
        return asyncio.run(
            sign_install_and_activate(
                unsigned_ipa=Path(args.ipa).resolve(),
                output_ipa=Path(args.out).resolve(),
                p12_pass=args.p12_pass,
                sign_only=args.sign_only,
                target_udid=args.udid.strip(),
            )
        )
    except Exception as exc:
        print(f"\n[签名/安装中止] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
