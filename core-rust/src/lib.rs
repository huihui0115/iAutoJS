//
//  lib.rs
//  iAutoJS 跨版本协议与 iOS 27 免电脑 6 位码自配对 / 免 VPN 纯软件隧道自激活 Rust FFI
//

use std::ffi::{c_char, c_void, CStr, CString};
use std::io::BufWriter;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV6};
use std::ptr;
use std::time::Duration;

#[allow(unused_imports)]
use idevice::dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader};
use idevice::lockdown::LockdownClient;
use idevice::pairing_file::PairingFile;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, PairableHost, PairableHostInfo, RemotePairingClient,
    RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
#[allow(unused_imports)]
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
    connect_timeout: Duration,
) -> Result<TcpStream, String> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let mut stream = tokio::time::timeout(
        connect_timeout,
        TcpStream::connect(proxy_addr),
    )
    .await
    .map_err(|_| format!("连接局域网自激活反射服务 ({proxy_addr}) 超时"))?
    .map_err(|e| format!("连接局域网自激活反射服务 ({proxy_addr}) 失败: {e}"))?;
    let _ = stream.set_nodelay(true);

    let io_timeout = connect_timeout.max(Duration::from_millis(1200));
    stream
        .write_all(&[0x05, 0x01, 0x00])
        .await
        .map_err(|e| format!("反射握手发送失败: {e}"))?;
    let mut method_resp = [0u8; 2];
    tokio::time::timeout(io_timeout, stream.read_exact(&mut method_resp))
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
    tokio::time::timeout(io_timeout.max(Duration::from_secs(2)), stream.read_exact(&mut resp_hdr))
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
            tokio::time::timeout(io_timeout, stream.read_exact(&mut dlen))
                .await
                .map_err(|_| "读取反射域名长度超时".to_string())?
                .map_err(|e| e.to_string())?;
            (dlen[0] as usize) + 2
        }
        other => return Err(format!("未知的反射地址类型: {other}")),
    };
    let mut rest = vec![0u8; skip_len];
    tokio::time::timeout(io_timeout, stream.read_exact(&mut rest))
        .await
        .map_err(|_| "读取反射绑定地址超时".to_string())?
        .map_err(|e| format!("读取反射绑定地址失败: {e}"))?;

    Ok(stream)
}

async fn connect_endpoint_with_timeout(
    host: &str,
    port: u16,
    scope_id: u32,
    timeout_override: Option<Duration>,
) -> Result<TcpStream, String> {
    // 0. 支持局域网零插线单端口反射语法: "via:<proxy_ip>:<proxy_port>@<phone_ip>"
    if let Some(spec) = host.strip_prefix("via:") {
        if let Some((proxy_part, target_part)) = spec.split_once('@') {
            let dur = timeout_override.unwrap_or(Duration::from_millis(1600));
            return connect_via_socks5_relay(proxy_part.trim(), target_part.trim(), port, dur).await;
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
        let wait_dur = timeout_override.unwrap_or_else(|| {
            if clean_host == "10.7.0.1" {
                Duration::from_millis(800)
            } else {
                Duration::from_millis(1500)
            }
        });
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
    let lookup_dur = timeout_override.unwrap_or(Duration::from_secs(3));
    let host_owned = clean_host.to_string();
    let addrs = tokio::time::timeout(lookup_dur, tokio::net::lookup_host((host_owned, port)))
        .await
        .map_err(|_| format!("解析地址 {clean_host}:{port} 超时"))?
        .map_err(|e| format!("解析地址 {clean_host}:{port} 失败: {e}"))?;

    let conn_dur = timeout_override.unwrap_or(Duration::from_secs(3));
    let mut last_err = String::from("无可用地址");
    for mut addr in addrs {
        if let SocketAddr::V6(ref mut v6) = addr {
            if v6.ip().is_unicast_link_local() && v6.scope_id() == 0 && scope_id != 0 {
                v6.set_scope_id(scope_id);
            }
        }
        match tokio::time::timeout(conn_dur, TcpStream::connect(addr)).await {
            Ok(Ok(s)) => {
                let _ = s.set_nodelay(true);
                return Ok(s);
            }
            Ok(Err(e)) => last_err = e.to_string(),
            Err(_) => last_err = "连接超时".to_string(),
        }
    }
    Err(format!("连接 {host}:{port} 失败: {last_err}"))
}

async fn connect_endpoint(host: &str, port: u16, scope_id: u32) -> Result<TcpStream, String> {
    connect_endpoint_with_timeout(host, port, scope_id, None).await
}

async fn establish_tunnel_port_and_key_with_stream(
    host: &str,
    port: u16,
    scope_id: u32,
    first_stream: TcpStream,
    rpf: &mut RpPairingFile,
) -> Result<(u16, Vec<u8>, Box<dyn std::any::Any>), String> {
    // 当目标端口是 49152 (_remotepairing._tcp 标准端口) 时，直接复用首连接走 RPPairing 握手并保持控制连接存活
    if port == 49152 {
        let rp_sock = RpPairingSocket::new(first_stream);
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

/// 轻量级直连 DTX 会话：直接按 message identifier 关联请求与回复帧，
/// 彻底规避 RemoteServerClient 在服务端返回负 channel 号 (-1) 时将回复帧丢弃导致的 8s+8s 假超时，
/// 并在进程内加载 XCTest 回调期间持续自动应答对端反向通道 ACK。
struct RawDtxConn<R: idevice::ReadWrite> {
    io: R,
    next_id: u32,
}

impl<R: idevice::ReadWrite> RawDtxConn<R> {
    fn new(io: R) -> Self {
        Self { io, next_id: 1 }
    }

    async fn write_empty_ack(&mut self, incoming_id: u32, reply_wire_ch: i32) {
        use tokio::io::AsyncWriteExt;
        let mut ack = Vec::with_capacity(48);
        ack.extend_from_slice(&0x1F3D5B79u32.to_le_bytes());
        ack.extend_from_slice(&32u32.to_le_bytes());
        ack.extend_from_slice(&0u16.to_le_bytes());
        ack.extend_from_slice(&1u16.to_le_bytes());
        ack.extend_from_slice(&16u32.to_le_bytes());
        ack.extend_from_slice(&incoming_id.to_le_bytes());
        ack.extend_from_slice(&1u32.to_le_bytes());
        ack.extend_from_slice(&reply_wire_ch.to_le_bytes());
        ack.extend_from_slice(&0u32.to_le_bytes());
        ack.extend_from_slice(&[0u8; 16]);
        let _ = self.io.write_all(&ack).await;
        let _ = self.io.flush().await;
    }

    async fn send_fire_and_forget(
        &mut self,
        channel: i32,
        method: &str,
        args: Option<Vec<AuxValue>>,
    ) -> Result<(), String> {
        use tokio::io::AsyncWriteExt;
        let id = self.next_id;
        self.next_id += 1;
        let hdr = MessageHeader::new(0, 1, id, 0, channel, false);
        let msg = Message::new(
            hdr,
            PayloadHeader::method_invocation(),
            args.map(Aux::from_values),
            Some(Value::String(method.into())),
        );
        self.io
            .write_all(&msg.serialize())
            .await
            .map_err(|e| format!("DTX 发送 {method} 失败: {e}"))?;
        self.io
            .flush()
            .await
            .map_err(|e| format!("DTX 刷新 {method} 失败: {e}"))?;
        Ok(())
    }

    async fn call_with_reply(
        &mut self,
        channel: i32,
        method: &str,
        args: Option<Vec<AuxValue>>,
        wait_dur: Duration,
    ) -> Result<Message, String> {
        use tokio::io::AsyncWriteExt;
        let req_id = self.next_id;
        self.next_id += 1;
        let hdr = MessageHeader::new(0, 1, req_id, 0, channel, true);
        let msg = Message::new(
            hdr,
            PayloadHeader::method_invocation(),
            args.map(Aux::from_values),
            Some(Value::String(method.into())),
        );
        self.io
            .write_all(&msg.serialize())
            .await
            .map_err(|e| format!("DTX 发送 {method} 失败: {e}"))?;
        self.io
            .flush()
            .await
            .map_err(|e| format!("DTX 刷新 {method} 失败: {e}"))?;

        tokio::time::timeout(wait_dur, async {
            loop {
                let incoming = Message::from_reader(&mut self.io)
                    .await
                    .map_err(|e| format!("DTX 读取 {method} 响应失败: {e}"))?;
                let raw_hdr = incoming.message_header.serialize();
                if raw_hdr.len() >= 32 {
                    let in_id =
                        u32::from_le_bytes([raw_hdr[16], raw_hdr[17], raw_hdr[18], raw_hdr[19]]);
                    let conv_idx =
                        u32::from_le_bytes([raw_hdr[20], raw_hdr[21], raw_hdr[22], raw_hdr[23]]);
                    let exp_reply =
                        u32::from_le_bytes([raw_hdr[28], raw_hdr[29], raw_hdr[30], raw_hdr[31]])
                            == 1;
                    if conv_idx > 0 && in_id == req_id {
                        return Ok(incoming);
                    }
                    if conv_idx == 0 && exp_reply {
                        let reply_wire_ch = -incoming.message_header.channel;
                        self.write_empty_ack(in_id, reply_wire_ch).await;
                    }
                }
            }
        })
        .await
        .map_err(|_| format!("等待 {method} 响应超时"))?
    }

    async fn open_channel(&mut self, code: u32, identifier: &str) -> Result<i32, String> {
        let ident_bytes = archive_to_bplist({
            let mut objects = Vec::with_capacity(2);
            objects.push(Value::String("$null".into()));
            objects.push(Value::String(identifier.into()));
            let mut top = Dictionary::new();
            top.insert("root".into(), Value::Uid(Uid::new(1)));
            let mut archive = Dictionary::new();
            archive.insert("$archiver".into(), Value::String("NSKeyedArchiver".into()));
            archive.insert("$objects".into(), Value::Array(objects));
            archive.insert("$top".into(), Value::Dictionary(top));
            archive.insert("$version".into(), Value::Integer(100000u64.into()));
            Value::Dictionary(archive)
        })?;
        let args = vec![AuxValue::U32(code), AuxValue::Array(ident_bytes)];
        let _ = self
            .call_with_reply(
                0,
                "_requestChannelWithCode:identifier:",
                Some(args),
                Duration::from_secs(6),
            )
            .await?;
        Ok(code as i32)
    }

    async fn pump_until_cancelled(mut self) {
        while let Ok(incoming) = Message::from_reader(&mut self.io).await {
            let raw_hdr = incoming.message_header.serialize();
            if raw_hdr.len() >= 32 {
                let in_id =
                    u32::from_le_bytes([raw_hdr[16], raw_hdr[17], raw_hdr[18], raw_hdr[19]]);
                let conv_idx =
                    u32::from_le_bytes([raw_hdr[20], raw_hdr[21], raw_hdr[22], raw_hdr[23]]);
                let exp_reply =
                    u32::from_le_bytes([raw_hdr[28], raw_hdr[29], raw_hdr[30], raw_hdr[31]]) == 1;
                if conv_idx == 0 && exp_reply {
                    let reply_wire_ch = -incoming.message_header.channel;
                    self.write_empty_ack(in_id, reply_wire_ch).await;
                }
            }
        }
    }
}

async fn announce_dtx_capabilities<R: idevice::ReadWrite>(
    conn: &mut RawDtxConn<R>,
) -> Result<(), String> {
    let mut caps = Dictionary::new();
    caps.insert(
        "com.apple.private.DTXBlockCompression".into(),
        Value::Integer(0i64.into()),
    );
    caps.insert(
        "com.apple.private.DTXConnection".into(),
        Value::Integer(1i64.into()),
    );
    conn.send_fire_and_forget(
        0,
        "_notifyOfPublishedCapabilities:",
        Some(vec![AuxValue::archived_value(Value::Dictionary(caps))]),
    )
    .await
}

async fn authorize_pid_over_dtx<
    R1: idevice::ReadWrite + 'static,
    R2: idevice::ReadWrite + 'static,
>(
    ctrl_io: R1,
    main_io: R2,
    ios_major_version: u8,
    target_pid: u32,
    auth_cb: &AuthCallback,
) -> Result<String, String> {
    let mut ctrl_conn = RawDtxConn::new(ctrl_io);
    let mut main_conn = RawDtxConn::new(main_io);

    announce_dtx_capabilities(&mut ctrl_conn).await?;
    announce_dtx_capabilities(&mut main_conn).await?;

    let proxy_ident = "dtxproxy:XCTestManager_IDEInterface:XCTestManager_DaemonConnectionInterface";
    let ctrl_ch = ctrl_conn.open_channel(1, proxy_ident).await?;
    let main_ch = main_conn.open_channel(1, proxy_ident).await?;

    let session_uuid = Uuid::new_v4();
    let session_upper = session_uuid.to_string().to_uppercase();

    // 1. 初始化 Control Session（按 message identifier 精确收取回复，毫秒级返回）
    if ios_major_version >= 17 {
        let empty_caps = archive_xct_capabilities(&[])?;
        let _ = ctrl_conn
            .call_with_reply(
                ctrl_ch,
                "_IDE_initiateControlSessionWithCapabilities:",
                Some(vec![AuxValue::Array(empty_caps)]),
                Duration::from_secs(6),
            )
            .await?;
    } else {
        let _ = ctrl_conn
            .call_with_reply(
                ctrl_ch,
                "_IDE_initiateControlSessionWithProtocolVersion:",
                Some(vec![AuxValue::archived_value(Value::Integer(36i64.into()))]),
                Duration::from_secs(6),
            )
            .await?;
    }

    // 2. 初始化 Main Session (绑定 SessionUUID)
    let uuid_bytes = archive_nsuuid(&session_uuid)?;
    if ios_major_version >= 17 {
        let ide_caps = archive_xct_capabilities(&[("XCTIssue capability", Value::Boolean(true))])?;
        let _ = main_conn
            .call_with_reply(
                main_ch,
                "_IDE_initiateSessionWithIdentifier:capabilities:",
                Some(vec![
                    AuxValue::Array(uuid_bytes),
                    AuxValue::Array(ide_caps),
                ]),
                Duration::from_secs(6),
            )
            .await?;
    } else {
        let _ = main_conn
            .call_with_reply(
                main_ch,
                "_IDE_initiateSessionWithIdentifier:forClient:atPath:protocolVersion:",
                Some(vec![
                    AuxValue::Array(uuid_bytes),
                    AuxValue::archived_value(Value::String("iAutoJS".into())),
                    AuxValue::archived_value(Value::String(
                        "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild".into(),
                    )),
                    AuxValue::archived_value(Value::Integer(36i64.into())),
                ]),
                Duration::from_secs(6),
            )
            .await?;
    }

    // 3. 授权主 App 进程 PID
    let auth_reply = ctrl_conn
        .call_with_reply(
            ctrl_ch,
            "_IDE_authorizeTestSessionWithProcessID:",
            Some(vec![AuxValue::archived_value(Value::Integer(
                (target_pid as i64).into(),
            ))]),
            Duration::from_secs(8),
        )
        .await?;

    match &auth_reply.data {
        Some(Value::Boolean(false)) => {
            return Err("testmanagerd 拒绝授权当前进程 PID (返回 false)".to_string());
        }
        Some(Value::Dictionary(dict))
            if dict.contains_key("NSLocalizedDescription") || dict.contains_key("error") =>
        {
            return Err(format!("testmanagerd 返回错误拒绝 PID 授权: {dict:?}"));
        }
        _ => {}
    }

    // 4. 在后台保持两条 DTX 通道存活并自动回 ACK，同时在 spawn_blocking 中回调 Swift 执行 XCTest 加载与握手
    let ctrl_pump = tokio::spawn(ctrl_conn.pump_until_cancelled());
    let main_pump = tokio::spawn(main_conn.pump_until_cancelled());

    if let Some(cb) = auth_cb.cb {
        if let Ok(uuid_c) = CString::new(session_upper.as_str()) {
            let ctx_bits = auth_cb.ctx as usize;
            let _ = tokio::task::spawn_blocking(move || {
                cb(uuid_c.as_ptr(), ctx_bits as *mut c_void);
            })
            .await;
        }
    }

    ctrl_pump.abort();
    main_pump.abort();

    Ok(session_upper)
}

async fn self_activate_rp_flow_with_stream(
    host: &str,
    port: u16,
    scope_id: u32,
    first_stream: TcpStream,
    pairing_path: &str,
    target_pid: u32,
    ios_major_version: u8,
    auth_cb: &AuthCallback,
) -> Result<(String, i32), String> {
    let mut rpf = RpPairingFile::read_from_file(pairing_path)
        .await
        .map_err(|e| format!("读取配对文件 {pairing_path} 失败: {e}"))?;

    let (tunnel_port, psk, rpc_guard) =
        establish_tunnel_port_and_key_with_stream(host, port, scope_id, first_stream, &mut rpf)
            .await?;

    let tunnel_stream = connect_endpoint(host, tunnel_port, scope_id).await?;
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

    let session_uuid = authorize_pid_over_dtx(
        ctrl_stream,
        main_stream,
        ios_major_version,
        target_pid,
        auth_cb,
    )
    .await?;

    // 保持 handle 与 RPPairing 控制连接直至授权回调完成后再释放
    drop(handle);
    drop(rpc_guard);

    Ok((session_uuid, rsd_count))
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
    let first_stream = connect_endpoint(&host, port, scope_id).await?;
    self_activate_rp_flow_with_stream(
        &host,
        port,
        scope_id,
        first_stream,
        &pairing_path,
        target_pid,
        ios_major_version,
        &auth_cb,
    )
    .await
}

/// 单 Tokio Runtime 并发 TCP/SOCKS5 探活竞速自激活：
/// 同时探测全部候选路由，首个连通的候选直接复用其 TcpStream 执行 CDTunnel 授权并立即取消其余任务，
/// 将多通道冷启自激活从最坏数十秒压缩至 <1.5s。
#[no_mangle]
pub unsafe extern "C" fn iauto_self_activate_rp_race(
    candidates_lines: *const c_char,
    pairing_file_path: *const c_char,
    target_pid: u32,
    ios_major_version: u8,
    probe_timeout_ms: u32,
    authorized_cb: IAutoAuthorizedCb,
    ctx: *mut c_void,
    out: *mut IAutoFFIResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = IAutoFFIResult::empty();

    let raw_lines = opt_str(candidates_lines, "");
    let pairing_path = opt_str(pairing_file_path, "");
    if pairing_path.is_empty() {
        (*out).error = to_cstr("未找到 rp_pairing_file.plist 配对文件，请先执行一次 6 位码配对");
        return 1;
    }

    let mut candidates: Vec<(String, u16, u32)> = Vec::new();
    for line in raw_lines.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.split('|');
        let host = parts.next().unwrap_or("").trim();
        let port: u16 = parts.next().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        let scope_id: u32 = parts.next().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        if !host.is_empty() && port > 0 {
            candidates.push((host.to_string(), port, scope_id));
        }
    }
    if candidates.is_empty() {
        (*out).error = to_cstr("候选地址列表为空");
        return 1;
    }

    let auth_cb = AuthCallback {
        cb: authorized_cb,
        ctx,
    };
    let major = if ios_major_version == 0 { 17 } else { ios_major_version };
    let probe_ms = if probe_timeout_ms < 250 {
        950u64
    } else {
        (probe_timeout_ms as u64).min(4500)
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
                self_activate_rp_race_flow(
                    candidates,
                    pairing_path,
                    target_pid,
                    major,
                    Duration::from_millis(probe_ms),
                    auth_cb,
                ),
            )
            .await
            .map_err(|_| "并发竞速自激活总耗时超过 18s 超时，已安全中止".to_string())?
        }) {
            Ok((session_uuid, rsd_count, hit_host, hit_port)) => {
                (*out).session_uuid = to_cstr(session_uuid);
                (*out).rsd_service_count = rsd_count;
                // 借用 device_name 字段回传命中的 "host|port"，零破坏原有结构体 ABI
                (*out).device_name = to_cstr(format!("{hit_host}|{hit_port}"));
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
            (*out).error = to_cstr("Rust FFI 并发竞速自激活发生内部异常 (已安全捕获避免闪退)");
            -1
        }
    }
}

async fn self_activate_rp_race_flow(
    candidates: Vec<(String, u16, u32)>,
    pairing_path: String,
    target_pid: u32,
    ios_major_version: u8,
    probe_timeout: Duration,
    auth_cb: AuthCallback,
) -> Result<(String, i32, String, u16), String> {
    let mut join_set: tokio::task::JoinSet<Result<(String, u16, u32, TcpStream), String>> =
        tokio::task::JoinSet::new();

    for (host, port, scope_id) in candidates {
        let dur = probe_timeout;
        join_set.spawn(async move {
            match connect_endpoint_with_timeout(&host, port, scope_id, Some(dur)).await {
                Ok(stream) => Ok((host, port, scope_id, stream)),
                Err(e) => Err(e),
            }
        });
    }

    let mut last_err = String::from("全部候选路由均不可达");
    while let Some(joined) = join_set.join_next().await {
        match joined {
            Ok(Ok((win_host, win_port, win_scope, first_stream))) => {
                match self_activate_rp_flow_with_stream(
                    &win_host,
                    win_port,
                    win_scope,
                    first_stream,
                    &pairing_path,
                    target_pid,
                    ios_major_version,
                    &auth_cb,
                )
                .await
                {
                    Ok((session_uuid, rsd_count)) => {
                        join_set.abort_all();
                        return Ok((session_uuid, rsd_count, win_host, win_port));
                    }
                    Err(e) => {
                        last_err = e;
                    }
                }
            }
            Ok(Err(e)) => {
                if e.contains("反射") || last_err == "全部候选路由均不可达" {
                    last_err = e;
                }
            }
            Err(_) => {}
        }
    }

    Err(last_err)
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
                Duration::from_secs(24),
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
            .map_err(|_| "本机 Lockdown 自激活总耗时超过 24s 超时，已安全中止".to_string())?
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
) -> Result<Box<dyn idevice::ReadWrite>, String> {
    let sock = connect_endpoint(host, lockdown_port, 0)
        .await
        .map_err(|e| format!("连接 lockdownd ({host}:{lockdown_port}) 失败: {e}"))?;
    let mut ld = LockdownClient::new(Idevice::new(Box::new(sock), label));
    let _ = ld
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
        idev.start_session(pf, false)
            .await
            .map_err(|e| format!("服务 TLS 握手失败: {e}"))?;
    }
    idev.get_socket()
        .ok_or_else(|| "无法提取底层传输流".to_string())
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

    let ctrl_io = open_lockdown_dtx(&host, port, &pf, svc_name, "iauto-ld-ctrl").await?;
    let main_io = open_lockdown_dtx(&host, port, &pf, svc_name, "iauto-ld-main").await?;

    authorize_pid_over_dtx(
        ctrl_io,
        main_io,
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
