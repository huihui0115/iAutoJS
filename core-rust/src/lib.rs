//
//  lib.rs
//  iAutoJS 跨版本协议与 iOS 27 免电脑 6 位码自配对 / 免 VPN 纯软件隧道自激活 Rust FFI
//

use std::ffi::{c_char, c_void, CStr, CString};
use std::io::BufWriter;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV6};
use std::ptr;
use std::time::Duration;

use idevice::dvt::{message::AuxValue, remote_server::RemoteServerClient};
use idevice::lockdown::LockdownClient;
use idevice::pairing_file::PairingFile;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, PairableHost, PairableHostInfo, RemotePairingClient,
    RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::{tcp, Idevice, IdeviceError, RemoteXpcClient};
use plist::{Dictionary, Uid, Value};
use tokio::net::{TcpListener, TcpStream};
use uuid::Uuid;

pub type IAutoPairReadyCb = Option<
    extern "C" fn(
        ctx: *mut c_void,
        service_id: *const c_char,
        port: u16,
        txt_keys: *const *const c_char,
        txt_vals: *const *const c_char,
        txt_count: usize,
    ),
>;

pub type IAutoPairPinCb = Option<extern "C" fn(pin: *const c_char, ctx: *mut c_void)>;
pub type IAutoAuthorizedCb = Option<extern "C" fn(session_uuid: *const c_char, ctx: *mut c_void)>;

#[repr(C)]
pub struct IAutoFFIResult {
    pub error: *mut c_char,
    pub device_name: *mut c_char,
    pub device_model: *mut c_char,
    pub device_udid: *mut c_char,
    pub pairing_file_path: *mut c_char,
    pub session_uuid: *mut c_char,
    pub rsd_service_count: i32,
}

impl IAutoFFIResult {
    fn empty() -> Self {
        Self {
            error: ptr::null_mut(),
            device_name: ptr::null_mut(),
            device_model: ptr::null_mut(),
            device_udid: ptr::null_mut(),
            pairing_file_path: ptr::null_mut(),
            session_uuid: ptr::null_mut(),
            rsd_service_count: 0,
        }
    }
}

fn to_cstr(s: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(s).unwrap_or_default().into_raw()
}

unsafe fn opt_str(p: *const c_char, default: &str) -> String {
    if p.is_null() {
        return default.to_string();
    }
    match CStr::from_ptr(p).to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => default.to_string(),
    }
}

struct PairCallbacks {
    ready: IAutoPairReadyCb,
    pin: IAutoPairPinCb,
    ctx: *mut c_void,
}
unsafe impl Send for PairCallbacks {}

struct AuthCallback {
    cb: IAutoAuthorizedCb,
    ctx: *mut c_void,
}
unsafe impl Send for AuthCallback {}

// ============================================================================
// NSKeyedArchive 辅助编码器（对齐 testmanagerd 协议所需的 NSUUID 与 XCTCapabilities）
// ============================================================================

fn archive_to_bplist(archive: Value) -> Result<Vec<u8>, String> {
    let mut writer = BufWriter::new(Vec::new());
    plist::to_writer_binary(&mut writer, &archive)
        .map_err(|e| format!("NSKeyedArchive 编码失败: {e}"))?;
    writer
        .into_inner()
        .map_err(|e| format!("缓冲区写入失败: {e}"))
}

fn archive_nsuuid(uuid: &Uuid) -> Result<Vec<u8>, String> {
    let mut class = Dictionary::new();
    class.insert(
        "$classes".into(),
        Value::Array(vec![Value::String("NSUUID".into())]),
    );
    class.insert("$classname".into(), Value::String("NSUUID".into()));

    let mut obj = Dictionary::new();
    obj.insert("$class".into(), Value::Uid(Uid::new(2)));
    obj.insert("NS.uuidbytes".into(), Value::Data(uuid.as_bytes().to_vec()));

    let mut top = Dictionary::new();
    top.insert("root".into(), Value::Uid(Uid::new(1)));

    let mut archive = Dictionary::new();
    archive.insert("$archiver".into(), Value::String("NSKeyedArchiver".into()));
    archive.insert(
        "$objects".into(),
        Value::Array(vec![
            Value::String("$null".into()),
            Value::Dictionary(obj),
            Value::Dictionary(class),
        ]),
    );
    archive.insert("$top".into(), Value::Dictionary(top));
    archive.insert("$version".into(), Value::Integer(100000u64.into()));

    archive_to_bplist(Value::Dictionary(archive))
}

fn archive_xct_capabilities(entries: &[(&str, Value)]) -> Result<Vec<u8>, String> {
    let mut objects = vec![Value::String("$null".into())];
    let root_uid = Uid::new(1);
    let caps_cls_uid = Uid::new(2);
    let dict_uid = Uid::new(3);
    let nsdict_cls_uid = Uid::new(4);

    let mut root = Dictionary::new();
    root.insert("$class".into(), Value::Uid(caps_cls_uid));
    root.insert("capabilities-dictionary".into(), Value::Uid(dict_uid));
    objects.push(Value::Dictionary(root));

    let mut caps_cls = Dictionary::new();
    caps_cls.insert(
        "$classes".into(),
        Value::Array(vec![Value::String("XCTCapabilities".into())]),
    );
    caps_cls.insert(
        "$classname".into(),
        Value::String("XCTCapabilities".into()),
    );
    objects.push(Value::Dictionary(caps_cls));

    // 先占位 index 3 与 4
    objects.push(Value::String("$placeholder_dict".into()));
    objects.push(Value::String("$placeholder_cls".into()));

    let key_base = 5u64;
    let mut key_uids = Vec::with_capacity(entries.len());
    let mut val_uids = Vec::with_capacity(entries.len());
    for (idx, (k, v)) in entries.iter().enumerate() {
        let k_uid = Uid::new(key_base + (idx as u64 * 2));
        let v_uid = Uid::new(key_base + (idx as u64 * 2) + 1);
        key_uids.push(Value::Uid(k_uid));
        val_uids.push(Value::Uid(v_uid));
        objects.push(Value::String((*k).to_string()));
        objects.push(v.clone());
    }

    let mut dict = Dictionary::new();
    dict.insert("$class".into(), Value::Uid(nsdict_cls_uid));
    dict.insert("NS.keys".into(), Value::Array(key_uids));
    dict.insert("NS.objects".into(), Value::Array(val_uids));
    objects[3] = Value::Dictionary(dict);

    let mut nsdict_cls = Dictionary::new();
    nsdict_cls.insert(
        "$classes".into(),
        Value::Array(vec![Value::String("NSDictionary".into())]),
    );
    nsdict_cls.insert("$classname".into(), Value::String("NSDictionary".into()));
    objects[4] = Value::Dictionary(nsdict_cls);

    let mut top = Dictionary::new();
    top.insert("root".into(), Value::Uid(root_uid));

    let mut archive = Dictionary::new();
    archive.insert("$archiver".into(), Value::String("NSKeyedArchiver".into()));
    archive.insert("$objects".into(), Value::Array(objects));
    archive.insert("$top".into(), Value::Dictionary(top));
    archive.insert("$version".into(), Value::Integer(100000u64.into()));

    archive_to_bplist(Value::Dictionary(archive))
}

// ============================================================================
// 1. iOS 27+ 免电脑本机 6 位码自配对 Host
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn iauto_pair_run_host(
    bind_addr: *const c_char,
    port: u16,
    host_name: *const c_char,
    host_model: *const c_char,
    out_path: *const c_char,
    ready_cb: IAutoPairReadyCb,
    pin_cb: IAutoPairPinCb,
    ctx: *mut c_void,
    out: *mut IAutoFFIResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = IAutoFFIResult::empty();

    let bind_addr = opt_str(bind_addr, "0.0.0.0");
    let host_name = opt_str(host_name, "iAutoJS");
    let host_model = opt_str(host_model, "Mac17,7");
    let out_path = opt_str(out_path, "rp_pairing_file.plist");
    let cbs = PairCallbacks {
        ready: ready_cb,
        pin: pin_cb,
        ctx,
    };

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => {
                (*out).error = to_cstr(format!("启动 Tokio 运行时失败: {e}"));
                return 1;
            }
        };

        match rt.block_on(run_pair_host(bind_addr, port, host_name, host_model, out_path, cbs)) {
            Ok((name, model, udid, saved_path)) => {
                (*out).device_name = to_cstr(name);
                (*out).device_model = to_cstr(model);
                (*out).device_udid = to_cstr(udid);
                (*out).pairing_file_path = to_cstr(saved_path);
                0
            }
            Err(e) => {
                (*out).error = to_cstr(e);
                1
            }
        }
    }));
    match result {
        Ok(code) => code,
        Err(_) => {
            (*out).error = to_cstr("Rust FFI 配对服务发生内部异常 (已安全捕获避免闪退)");
            -1
        }
    }
}

async fn run_pair_host(
    bind_addr: String,
    port: u16,
    name: String,
    model: String,
    out_path: String,
    cbs: PairCallbacks,
) -> Result<(String, String, String, String), String> {
    let ip: IpAddr = bind_addr
        .parse()
        .unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
    let listener = TcpListener::bind(SocketAddr::new(ip, port))
        .await
        .map_err(|e| format!("绑定配对监听端口失败 ({bind_addr}:{port}): {e}"))?;
    let real_port = listener
        .local_addr()
        .map_err(|e| format!("读取本地监听端口失败: {e}"))?
        .port();

    let mut pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, &model);
    let service_id = pairing_file.identifier.clone();

    emit_pair_ready(&cbs, &service_id, real_port, &host_info);

    let (stream, _peer) = tokio::time::timeout(Duration::from_secs(180), listener.accept())
        .await
        .map_err(|_| "等待系统配对连接超时 (180s)，请重试并在『设置 › 开发者』中点击 iAutoJS".to_string())?
        .map_err(|e| format!("接收配对连接失败: {e}"))?;

    let socket = RpPairingSocket::new_device(stream);
    let mut host = PairableHost::new(socket, host_info);
    let pin_cb = cbs.pin;
    let ctx_bits = cbs.ctx as usize;

    let peer = host
        .accept(&mut pairing_file, move |pin| async move {
            if let Some(cb) = pin_cb {
                if let Ok(c) = CString::new(pin) {
                    cb(c.as_ptr(), ctx_bits as *mut c_void);
                }
            }
        })
        .await
        .map_err(|e| format!("6 位码配对握手失败: {e}"))?;

    pairing_file
        .write_to_file(&out_path)
        .await
        .map_err(|e| format!("保存配对文件失败: {e}"))?;

    Ok((peer.name, peer.model, peer.remotepairing_udid, out_path))
}

fn emit_pair_ready(cbs: &PairCallbacks, service_id: &str, port: u16, host_info: &PairableHostInfo) {
    let Some(cb) = cbs.ready else { return };
    let records = host_info.mdns_txt_records(service_id);
    let mut keys: Vec<CString> = Vec::with_capacity(records.len());
    let mut vals: Vec<CString> = Vec::with_capacity(records.len());
    for (k, v) in &records {
        keys.push(CString::new(k.as_str()).unwrap_or_default());
        vals.push(CString::new(v.as_str()).unwrap_or_default());
    }
    let key_ptrs: Vec<*const c_char> = keys.iter().map(|s| s.as_ptr()).collect();
    let val_ptrs: Vec<*const c_char> = vals.iter().map(|s| s.as_ptr()).collect();
    if let Ok(id_c) = CString::new(service_id) {
        cb(
            cbs.ctx,
            id_c.as_ptr(),
            port,
            key_ptrs.as_ptr(),
            val_ptrs.as_ptr(),
            records.len(),
        );
    }
}

// ============================================================================
// 2. iOS 17 - 27 免电脑、免 VPN 纯软件用户态 CDTunnel 本机自激活
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn iauto_self_activate_rp(
    host_addr: *const c_char,
    port: u16,
    scope_id: u32,
    pairing_file_path: *const c_char,
    target_pid: u32,
    ios_major_version: u8,
    authorized_cb: IAutoAuthorizedCb,
    ctx: *mut c_void,
    out: *mut IAutoFFIResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = IAutoFFIResult::empty();

    let host_addr = opt_str(host_addr, "");
    let pairing_path = opt_str(pairing_file_path, "");
    if host_addr.is_empty() || port == 0 {
        (*out).error = to_cstr("未提供有效的本机 RemotePairing / remoted 地址与端口");
        return 1;
    }
    if pairing_path.is_empty() {
        (*out).error = to_cstr("未找到 rp_pairing_file.plist 配对文件，请先执行一次 6 位码配对");
        return 1;
    }

    let auth_cb = AuthCallback {
        cb: authorized_cb,
        ctx,
    };

    let major = if ios_major_version == 0 { 17 } else { ios_major_version };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => {
                (*out).error = to_cstr(format!("启动 Tokio 运行时失败: {e}"));
                return 1;
            }
        };

        match rt.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(18),
                self_activate_rp_flow(
                    host_addr,
                    port,
                    scope_id,
                    pairing_path,
                    target_pid,
                    major,
                    auth_cb,
                ),
            )
            .await
            .map_err(|_| "本机 CDTunnel 自激活总耗时超过 18s 超时，已安全中止".to_string())?
        }) {
            Ok((session_uuid, rsd_count)) => {
                (*out).session_uuid = to_cstr(session_uuid);
                (*out).rsd_service_count = rsd_count;
                0
            }
            Err(e) => {
                (*out).error = to_cstr(e);
                1
            }
        }
    }));
    match result {
        Ok(code) => code,
        Err(_) => {
            (*out).error = to_cstr("Rust FFI 自激活(RP)发生内部异常 (已安全捕获避免闪退)");
            -1
        }
    }
}

async fn connect_via_socks5_relay(
    proxy_addr: &str,
    target_ip_str: &str,
    target_port: u16,
) -> Result<TcpStream, String> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let mut stream = tokio::time::timeout(
        Duration::from_millis(1600),
        TcpStream::connect(proxy_addr),
    )
    .await
    .map_err(|_| format!("连接局域网自激活反射服务 ({proxy_addr}) 超时"))?
    .map_err(|e| format!("连接局域网自激活反射服务 ({proxy_addr}) 失败: {e}"))?;
    let _ = stream.set_nodelay(true);

    stream
        .write_all(&[0x05, 0x01, 0x00])
        .await
        .map_err(|e| format!("反射握手发送失败: {e}"))?;
    let mut method_resp = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut method_resp))
        .await
        .map_err(|_| "反射服务握手超时".to_string())?
        .map_err(|e| format!("反射握手读取失败: {e}"))?;
    if method_resp != [0x05, 0x00] {
        return Err(format!("反射服务握手响应异常: {method_resp:?}"));
    }

    let clean_target = target_ip_str.split('%').next().unwrap_or(target_ip_str);
    let target_ip: IpAddr = clean_target
        .parse()
        .map_err(|e| format!("无效反射目标 IP ({clean_target}): {e}"))?;

    let mut req = Vec::with_capacity(22);
    req.extend_from_slice(&[0x05, 0x01, 0x00]);
    match target_ip {
        IpAddr::V4(v4) => {
            req.push(0x01);
            req.extend_from_slice(&v4.octets());
        }
        IpAddr::V6(v6) => {
            req.push(0x04);
            req.extend_from_slice(&v6.octets());
        }
    }
    req.extend_from_slice(&target_port.to_be_bytes());
    stream
        .write_all(&req)
        .await
        .map_err(|e| format!("反射目标请求发送失败: {e}"))?;

    let mut resp_hdr = [0u8; 4];
    tokio::time::timeout(Duration::from_secs(4), stream.read_exact(&mut resp_hdr))
        .await
        .map_err(|_| "等待反射连接本机守护进程超时".to_string())?
        .map_err(|e| format!("读取反射响应失败: {e}"))?;
    if resp_hdr[0] != 0x05 || resp_hdr[1] != 0x00 {
        return Err(format!(
            "反射连接本机端口 {target_port} 被拒绝 (rep={})",
            resp_hdr[1]
        ));
    }
    let skip_len = match resp_hdr[3] {
        0x01 => 4 + 2,
        0x04 => 16 + 2,
        0x03 => {
            let mut dlen = [0u8; 1];
            tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut dlen))
                .await
                .map_err(|_| "读取反射域名长度超时".to_string())?
                .map_err(|e| e.to_string())?;
            (dlen[0] as usize) + 2
        }
        other => return Err(format!("未知的反射地址类型: {other}")),
    };
    let mut rest = vec![0u8; skip_len];
    tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut rest))
        .await
        .map_err(|_| "读取反射绑定地址超时".to_string())?
        .map_err(|e| format!("读取反射绑定地址失败: {e}"))?;

    Ok(stream)
}

async fn connect_endpoint(host: &str, port: u16, scope_id: u32) -> Result<TcpStream, String> {
    // 0. 支持局域网零插线单端口反射语法: "via:<proxy_ip>:<proxy_port>@<phone_ip>"
    if let Some(spec) = host.strip_prefix("via:") {
        if let Some((proxy_part, target_part)) = spec.split_once('@') {
            return connect_via_socks5_relay(proxy_part.trim(), target_part.trim(), port).await;
        }
    }

    // 1. 尝试直接解析 IP（兼容 10.7.0.1 虚拟回环与 IPv6 link-local fe80::%en0 scope_id）
    let clean_host = host.split('%').next().unwrap_or(host);
    if let Ok(ip) = clean_host.parse::<IpAddr>() {
        let sock = match ip {
            IpAddr::V6(v6) if v6.is_unicast_link_local() => {
                SocketAddr::V6(SocketAddrV6::new(v6, port, 0, scope_id))
            }
            _ => SocketAddr::new(ip, port),
        };
        let wait_dur = if clean_host == "10.7.0.1" {
            Duration::from_millis(800)
        } else {
            Duration::from_millis(1500)
        };
        match tokio::time::timeout(wait_dur, TcpStream::connect(sock)).await {
            Ok(Ok(s)) => {
                let _ = s.set_nodelay(true);
                return Ok(s);
            }
            Ok(Err(e)) => return Err(format!("连接 {clean_host}:{port} 失败: {e}")),
            Err(_) => return Err(format!("连接 {clean_host}:{port} 超时")),
        }
    }

    // 2. 尝试域名解析 (.local mDNS 主机名)
    let addrs = tokio::net::lookup_host((clean_host, port))
        .await
        .map_err(|e| format!("解析地址 {clean_host}:{port} 失败: {e}"))?;

    let mut last_err = String::from("无可用地址");
    for mut addr in addrs {
        if let SocketAddr::V6(ref mut v6) = addr {
            if v6.ip().is_unicast_link_local() && v6.scope_id() == 0 && scope_id != 0 {
                v6.set_scope_id(scope_id);
            }
        }
        match tokio::time::timeout(Duration::from_secs(4), TcpStream::connect(addr)).await {
            Ok(Ok(s)) => return Ok(s),
            Ok(Err(e)) => last_err = e.to_string(),
            Err(_) => last_err = "连接超时".to_string(),
        }
    }
    Err(format!("连接 {host}:{port} 失败: {last_err}"))
}

async fn establish_tunnel_port_and_key(
    host: &str,
    port: u16,
    scope_id: u32,
    rpf: &mut RpPairingFile,
) -> Result<(u16, Vec<u8>, Box<dyn std::any::Any>), String> {
    // 当目标端口是 49152 (_remotepairing._tcp 标准端口) 时，直接走 RPPairing 握手并保持控制连接存活直至隧道授权完成
    if port == 49152 {
        let direct_stream = connect_endpoint(host, port, scope_id).await?;
        let rp_sock = RpPairingSocket::new(direct_stream);
        let mut rpc = RemotePairingClient::new(rp_sock, "iAutoJS");
        rpc.connect(rpf, || async { "000000".to_string() })
            .await
            .map_err(|e| format!("RPPairing 验证配对文件失败: {e}"))?;
        let tunnel_port = rpc
            .create_tcp_listener()
            .await
            .map_err(|e| format!("RPPairing create_tcp_listener 失败: {e}"))?;
        let psk = rpc.encryption_key().to_vec();
        return Ok((tunnel_port, psk, Box::new(rpc)));
    }

    // 路线 A：标准 iOS _remoted._tcp (RSD -> untrusted.tunnelservice -> RemoteXpcClient -> RemotePairingClient)
    let first_stream = connect_endpoint(host, port, scope_id).await?;
    if let Ok(Ok(hs)) = tokio::time::timeout(Duration::from_secs(3), RsdHandshake::new(first_stream)).await {
        let ts = hs
            .services
            .get("com.apple.internal.dt.coredevice.untrusted.tunnelservice")
            .ok_or_else(|| "remoted RSD 中未找到 untrusted.tunnelservice".to_string())?;
        let ts_stream = connect_endpoint(host, ts.port, scope_id).await?;
        let mut xpc = RemoteXpcClient::new(ts_stream)
            .await
            .map_err(|e| format!("建立 tunnelservice XPC 失败: {e}"))?;
        xpc.do_handshake()
            .await
            .map_err(|e| format!("tunnelservice XPC 握手失败: {e}"))?;
        let _ = xpc.recv_root().await;

        let mut rpc = RemotePairingClient::new(xpc, "iAutoJS");
        rpc.connect(rpf, || async { "000000".to_string() })
            .await
            .map_err(|e| format!("验证配对凭证失败 (请检查配对文件是否有效): {e}"))?;
        let tunnel_port = rpc
            .create_tcp_listener()
            .await
            .map_err(|e| format!("请求建立 CDTunnel 监听端口失败: {e}"))?;
        let psk = rpc.encryption_key().to_vec();
        return Ok((tunnel_port, psk, Box::new(rpc)));
    }

    // 路线 B：非 49152 端口但实际为 RPPairing socket (_remotepairing._tcp)
    let second_stream = connect_endpoint(host, port, scope_id).await?;
    let rp_sock = RpPairingSocket::new(second_stream);
    let mut rpc = RemotePairingClient::new(rp_sock, "iAutoJS");
    rpc.connect(rpf, || async { "000000".to_string() })
        .await
        .map_err(|e| format!("RPPairing 验证配对文件失败: {e}"))?;
    let tunnel_port = rpc
        .create_tcp_listener()
        .await
        .map_err(|e| format!("RPPairing create_tcp_listener 失败: {e}"))?;
    let psk = rpc.encryption_key().to_vec();
    Ok((tunnel_port, psk, Box::new(rpc)))
}

async fn announce_dtx_capabilities<R: idevice::ReadWrite>(
    client: &mut RemoteServerClient<R>,
) -> Result<(), IdeviceError> {
    let mut caps = Dictionary::new();
    caps.insert(
        "com.apple.private.DTXBlockCompression".into(),
        Value::Integer(0i64.into()),
    );
    caps.insert(
        "com.apple.private.DTXConnection".into(),
        Value::Integer(1i64.into()),
    );
    client
        .root_channel()
        .call_method(
            Some("_notifyOfPublishedCapabilities:"),
            Some(vec![AuxValue::archived_value(Value::Dictionary(caps))]),
            false,
        )
        .await
}

async fn authorize_pid_over_dtx<R1: idevice::ReadWrite, R2: idevice::ReadWrite>(
    ctrl_client: &mut RemoteServerClient<R1>,
    main_client: &mut RemoteServerClient<R2>,
    ios_major_version: u8,
    target_pid: u32,
    auth_cb: &AuthCallback,
) -> Result<String, String> {
    announce_dtx_capabilities(ctrl_client)
        .await
        .map_err(|e| format!("ctrl DTX capabilities 协商失败: {e}"))?;
    announce_dtx_capabilities(main_client)
        .await
        .map_err(|e| format!("main DTX capabilities 协商失败: {e}"))?;

    let proxy_ident = "dtxproxy:XCTestManager_IDEInterface:XCTestManager_DaemonConnectionInterface";
    let mut ctrl_ch = ctrl_client
        .make_channel(proxy_ident)
        .await
        .map_err(|e| format!("打开 ctrl testmanagerd 通道失败: {e}"))?;
    let mut main_ch = main_client
        .make_channel(proxy_ident)
        .await
        .map_err(|e| format!("打开 main testmanagerd 通道失败: {e}"))?;

    let session_uuid = Uuid::new_v4();
    let session_upper = session_uuid.to_string().to_uppercase();

    // 1. 初始化 Control Session
    if ios_major_version >= 17 {
        let empty_caps = archive_xct_capabilities(&[])?;
        ctrl_ch
            .call_method(
                Some("_IDE_initiateControlSessionWithCapabilities:"),
                Some(vec![AuxValue::Array(empty_caps)]),
                true,
            )
            .await
            .map_err(|e| format!("调用 initControlSession 失败: {e}"))?;
        let _ = tokio::time::timeout(Duration::from_secs(8), ctrl_ch.read_message()).await;
    } else {
        ctrl_ch
            .call_method(
                Some("_IDE_initiateControlSessionWithProtocolVersion:"),
                Some(vec![AuxValue::archived_value(Value::Integer(36i64.into()))]),
                true,
            )
            .await
            .map_err(|e| format!("调用 initControlSession(v36) 失败: {e}"))?;
        let _ = tokio::time::timeout(Duration::from_secs(8), ctrl_ch.read_message()).await;
    }

    // 2. 初始化 Main Session (绑定 SessionUUID)
    let uuid_bytes = archive_nsuuid(&session_uuid)?;
    if ios_major_version >= 17 {
        let ide_caps = archive_xct_capabilities(&[("XCTIssue capability", Value::Boolean(true))])?;
        main_ch
            .call_method(
                Some("_IDE_initiateSessionWithIdentifier:capabilities:"),
                Some(vec![
                    AuxValue::Array(uuid_bytes),
                    AuxValue::Array(ide_caps),
                ]),
                true,
            )
            .await
            .map_err(|e| format!("调用 initiateSessionWithIdentifier 失败: {e}"))?;
        let _ = tokio::time::timeout(Duration::from_secs(8), main_ch.read_message()).await;
    } else {
        main_ch
            .call_method(
                Some("_IDE_initiateSessionWithIdentifier:forClient:atPath:protocolVersion:"),
                Some(vec![
                    AuxValue::Array(uuid_bytes),
                    AuxValue::archived_value(Value::String("iAutoJS".into())),
                    AuxValue::archived_value(Value::String(
                        "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild".into(),
                    )),
                    AuxValue::archived_value(Value::Integer(36i64.into())),
                ]),
                true,
            )
            .await
            .map_err(|e| format!("调用 initiateSession(iOS 15-16) 失败: {e}"))?;
        let _ = tokio::time::timeout(Duration::from_secs(8), main_ch.read_message()).await;
    }

    // 3. 授权主 App 进程 PID
    ctrl_ch
        .call_method(
            Some("_IDE_authorizeTestSessionWithProcessID:"),
            Some(vec![AuxValue::archived_value(Value::Integer(
                (target_pid as i64).into(),
            ))]),
            true,
        )
        .await
        .map_err(|e| format!("调用 authorizeTestSession(PID={target_pid}) 失败: {e}"))?;

    let auth_reply = tokio::time::timeout(Duration::from_secs(10), ctrl_ch.read_message())
        .await
        .map_err(|_| "等待 testmanagerd PID 授权响应超时".to_string())?
        .map_err(|e| format!("读取 PID 授权响应失败: {e}"))?;

    match &auth_reply.data {
        Some(Value::Boolean(false)) => {
            return Err("testmanagerd 拒绝授权当前进程 PID (返回 false)".to_string());
        }
        Some(Value::Dictionary(dict)) if dict.contains_key("NSLocalizedDescription") || dict.contains_key("error") => {
            return Err(format!("testmanagerd 返回错误拒绝 PID 授权: {dict:?}"));
        }
        _ => {}
    }

    // 4. 在保持 DTX 会话不断开的同一刻，回调 Swift 进程内加载 XCTest 并建立 DaemonSession 握手
    if let Some(cb) = auth_cb.cb {
        if let Ok(uuid_c) = CString::new(session_upper.as_str()) {
            cb(uuid_c.as_ptr(), auth_cb.ctx);
        }
    }

    Ok(session_upper)
}

async fn self_activate_rp_flow(
    host: String,
    port: u16,
    scope_id: u32,
    pairing_path: String,
    target_pid: u32,
    ios_major_version: u8,
    auth_cb: AuthCallback,
) -> Result<(String, i32), String> {
    let mut rpf = RpPairingFile::read_from_file(&pairing_path)
        .await
        .map_err(|e| format!("读取配对文件 {pairing_path} 失败: {e}"))?;

    let (tunnel_port, psk, rpc_guard) =
        establish_tunnel_port_and_key(&host, port, scope_id, &mut rpf).await?;

    let tunnel_stream = connect_endpoint(&host, tunnel_port, scope_id).await?;
    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, &psk)
        .await
        .map_err(|e| format!("建立纯软件 TLS-PSK CDTunnel 失败: {e}"))?;

    let client_ip: IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|e| format!("无效隧道客户端 IP: {e}"))?;
    let server_ip: IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|e| format!("无效隧道服务端 IP: {e}"))?;
    let rsd_port = tunnel.info.server_rsd_port;
    let mtu = tunnel.info.mtu as usize;

    let raw_stream = tunnel.into_inner();
    let mut adapter = tcp::adapter::Adapter::new(Box::new(raw_stream), client_ip, server_ip);
    if mtu > 120 {
        adapter.set_mss(mtu.saturating_sub(60));
    }
    let mut handle = adapter.to_async_handle();

    let rsd_stream = handle
        .connect(rsd_port)
        .await
        .map_err(|e| format!("通过软件隧道连接 RSD 端口 ({rsd_port}) 失败: {e}"))?;
    let handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("隧道内 RSD 握手失败: {e}"))?;

    let rsd_count = handshake.services.len() as i32;
    let tm_service = handshake
        .services
        .get("com.apple.dt.testmanagerd.remote")
        .ok_or_else(|| {
            "未在 RSD 服务列表中找到 testmanagerd.remote（若手机刚重启过，请先用电脑一键激活器挂载一次 DDI）".to_string()
        })?;
    let tm_port = tm_service.port;

    let ctrl_stream = handle
        .connect(tm_port)
        .await
        .map_err(|e| format!("连接 testmanagerd(ctrl) 失败: {e}"))?;
    let main_stream = handle
        .connect(tm_port)
        .await
        .map_err(|e| format!("连接 testmanagerd(main) 失败: {e}"))?;

    let mut ctrl_client = RemoteServerClient::with_label(ctrl_stream, "iauto-tm-ctrl");
    let mut main_client = RemoteServerClient::with_label(main_stream, "iauto-tm-main");

    let session_uuid = authorize_pid_over_dtx(&mut ctrl_client, &mut main_client, ios_major_version, target_pid, &auth_cb).await?;

    // 保持 handle 与 RPPairing 控制连接直至授权回调完成后再释放
    drop(ctrl_client);
    drop(main_client);
    drop(handle);
    drop(rpc_guard);

    Ok((session_uuid, rsd_count))
}

// ============================================================================
// 3. iOS 15 - 16 传统 Lockdown 配对文件自激活
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn iauto_self_activate_lockdown(
    host_addr: *const c_char,
    port: u16,
    pairing_file_path: *const c_char,
    target_pid: u32,
    ios_major_version: u8,
    authorized_cb: IAutoAuthorizedCb,
    ctx: *mut c_void,
    out: *mut IAutoFFIResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = IAutoFFIResult::empty();

    let host_addr = opt_str(host_addr, "127.0.0.1");
    let port = if port == 0 { 62078 } else { port };
    let pairing_path = opt_str(pairing_file_path, "");
    if pairing_path.is_empty() {
        (*out).error = to_cstr("未提供 Lockdown 配对文件路径");
        return 1;
    }

    let auth_cb = AuthCallback {
        cb: authorized_cb,
        ctx,
    };

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => {
                (*out).error = to_cstr(format!("启动 Tokio 运行时失败: {e}"));
                return 1;
            }
        };

        match rt.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(18),
                self_activate_lockdown_flow(
                    host_addr,
                    port,
                    pairing_path,
                    target_pid,
                    ios_major_version,
                    auth_cb,
                ),
            )
            .await
            .map_err(|_| "本机 Lockdown 自激活总耗时超过 18s 超时，已安全中止".to_string())?
        }) {
            Ok(session_uuid) => {
                (*out).session_uuid = to_cstr(session_uuid);
                0
            }
            Err(e) => {
                (*out).error = to_cstr(e);
                1
            }
        }
    }));
    match result {
        Ok(code) => code,
        Err(_) => {
            (*out).error = to_cstr("Rust FFI 自激活(Lockdown)发生内部异常 (已安全捕获避免闪退)");
            -1
        }
    }
}

async fn open_lockdown_dtx(
    host: &str,
    lockdown_port: u16,
    pf: &PairingFile,
    service_name: &str,
    label: &str,
) -> Result<RemoteServerClient<Box<dyn idevice::ReadWrite>>, String> {
    let sock = connect_endpoint(host, lockdown_port, 0)
        .await
        .map_err(|e| format!("连接 lockdownd ({host}:{lockdown_port}) 失败: {e}"))?;
    let mut ld = LockdownClient::new(Idevice::new(Box::new(sock), label));
    let legacy = ld
        .start_session(pf)
        .await
        .map_err(|e| format!("lockdownd TLS 会话启动失败: {e}"))?;

    let (svc_port, use_ssl) = ld
        .start_service(service_name)
        .await
        .map_err(|e| format!("启动服务 {service_name} 失败 (请确认已挂载 DDI): {e}"))?;

    let svc_sock = connect_endpoint(host, svc_port, 0)
        .await
        .map_err(|e| format!("连接服务端口 {svc_port} 失败: {e}"))?;
    let mut idev = Idevice::new(Box::new(svc_sock), label);
    if use_ssl {
        idev.start_session(pf, legacy)
            .await
            .map_err(|e| format!("服务 TLS 握手失败: {e}"))?;
    }
    let raw = idev
        .get_socket()
        .ok_or_else(|| "无法提取底层传输流".to_string())?;
    Ok(RemoteServerClient::with_label(raw, label))
}

async fn self_activate_lockdown_flow(
    host: String,
    port: u16,
    pairing_path: String,
    target_pid: u32,
    ios_major_version: u8,
    auth_cb: AuthCallback,
) -> Result<String, String> {
    let pf = PairingFile::read_from_file(&pairing_path)
        .map_err(|e| format!("解析 Lockdown 配对文件失败: {e}"))?;

    let svc_name = if ios_major_version >= 14 {
        "com.apple.testmanagerd.lockdown.secure"
    } else {
        "com.apple.testmanagerd.lockdown"
    };

    let mut ctrl_client = open_lockdown_dtx(&host, port, &pf, svc_name, "iauto-ld-ctrl").await?;
    let mut main_client = open_lockdown_dtx(&host, port, &pf, svc_name, "iauto-ld-main").await?;

    authorize_pid_over_dtx(
        &mut ctrl_client,
        &mut main_client,
        ios_major_version,
        target_pid,
        &auth_cb,
    )
    .await
}

// ============================================================================
// 内存释放
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn iauto_result_free(r: *mut IAutoFFIResult) {
    if r.is_null() {
        return;
    }
    for p in [
        (*r).error,
        (*r).device_name,
        (*r).device_model,
        (*r).device_udid,
        (*r).pairing_file_path,
        (*r).session_uuid,
    ] {
        if !p.is_null() {
            drop(CString::from_raw(p));
        }
    }
    *r = IAutoFFIResult::empty();
}
