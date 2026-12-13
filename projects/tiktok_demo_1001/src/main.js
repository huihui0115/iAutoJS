// 主入口文件：负责读取手机 UI 界面参数并串联各个业务子模块
const { prepareDeviceEnv } = require("./utils/env");
const { runWarmupTask } = require("./tasks/warmup");

// 1. 读取用户在手机参数界面 (ui/ui.json) 填写的配置
const cfg = ui.getConfig();
toast("脚本已启动 · 机型: " + getDeviceModel());
log("[Main] 当前运行配置:", JSON.stringify(cfg));

// 2. 执行环境、保活与 VPN 检查
prepareDeviceEnv(cfg);

// 3. 执行主业务模块
runWarmupTask(cfg);
