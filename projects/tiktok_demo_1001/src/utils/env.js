// 环境检查与防杀后台子模块 (src/utils/env.js)
exports.prepareDeviceEnv = function (cfg) {
  // 开启苹果 7 双重防杀后台保活
  keepAlive({ audio: true, location: true });
  setOcrLang(["en-US"]);
  setOcrMode("fast");

  log("[Env] 手机型号:", getDeviceModel(), "| 剩余空间:", device.freeDiskMB(), "MB");
  log("[Env] 当前前台包名:", currentApp(), "| VPN 状态:", isVpnActive());

  if (cfg.autoVpn && !isVpnActive()) {
    toast("检测到 VPN 未连接，正在自动开启 VPN...");
    vpnOn();
  }
};
