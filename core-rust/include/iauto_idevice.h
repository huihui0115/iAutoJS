#ifndef IAUTO_IDEVICE_H
#define IAUTO_IDEVICE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 当 Rust 绑定好本机 RemotePairing 配对监听端口后回调给 Swift，由 Swift NetService 广播 Bonjour 记录
typedef void (*IAutoPairReadyCb)(
    void *ctx,
    const char *service_id,
    uint16_t port,
    const char *const *txt_keys,
    const char *const *txt_vals,
    size_t txt_count
);

/// 当系统连接过来并发起 6 位 PIN 码挑战时回调给 Swift，提示用户在系统设置中输入
typedef void (*IAutoPairPinCb)(const char *pin, void *ctx);

/// 当本机自激活通过 testmanagerd 授权好主 App PID 后（在 DTX 会话存活期间）同步回调给 Swift，执行进程内 dlopen + DaemonSession 握手
typedef void (*IAutoAuthorizedCb)(const char *session_uuid, void *ctx);

typedef struct {
    char *error;
    char *device_name;
    char *device_model;
    char *device_udid;
    char *pairing_file_path;
    char *session_uuid;
    int32_t rsd_service_count;
} IAutoFFIResult;

/// 启动 iOS 27+ 免电脑本机 6 位码自配对服务，成功后将 rp_pairing_file.plist 写入 out_path。返回 0 表示成功。
int32_t iauto_pair_run_host(
    const char *bind_addr,
    uint16_t port,
    const char *host_name,
    const char *host_model,
    const char *out_path,
    IAutoPairReadyCb ready_cb,
    IAutoPairPinCb pin_cb,
    void *ctx,
    IAutoFFIResult *out
);

/// 使用已保存的 rp_pairing_file.plist，经纯软件用户态 CDTunnel (免 VPN 权限) 连接本机 testmanagerd 授权自身 PID，并在会话保持期间触发 authorized_cb。返回 0 表示成功。
int32_t iauto_self_activate_rp(
    const char *host_addr,
    uint16_t port,
    uint32_t scope_id,
    const char *pairing_file_path,
    uint32_t target_pid,
    uint8_t ios_major_version,
    IAutoAuthorizedCb authorized_cb,
    void *ctx,
    IAutoFFIResult *out
);

/// 单 Tokio Runtime 并发 TCP/SOCKS5 竞速探活自激活：
/// candidates_lines 为按换行分隔的 "host|port|scope_id" 列表；首个连通的候选直接复用连接进入 CDTunnel 授权并取消其余任务；
/// 命中结果 "host|port" 回写于 out->device_name。返回 0 表示成功。
int32_t iauto_self_activate_rp_race(
    const char *candidates_lines,
    const char *pairing_file_path,
    uint32_t target_pid,
    uint8_t ios_major_version,
    uint32_t probe_timeout_ms,
    IAutoAuthorizedCb authorized_cb,
    void *ctx,
    IAutoFFIResult *out
);

/// 使用传统 iOS 15-16 Lockdown 配对文件，连接 lockdownd (62078) 经 testmanagerd.lockdown.secure 授权自身 PID。返回 0 表示成功。
int32_t iauto_self_activate_lockdown(
    const char *host_addr,
    uint16_t port,
    const char *pairing_file_path,
    uint32_t target_pid,
    uint8_t ios_major_version,
    IAutoAuthorizedCb authorized_cb,
    void *ctx,
    IAutoFFIResult *out
);

/// 释放 IAutoFFIResult 内分配的 C 字符串
void iauto_result_free(IAutoFFIResult *r);

#ifdef __cplusplus
}
#endif

#endif /* IAUTO_IDEVICE_H */
