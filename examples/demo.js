/// <reference path="../types/iauto.d.ts" />

/**
 * iAutoJS 示例脚本
 * 1. Stage 1 未激活时：可直接运行本脚本前段，验证 JavaScriptCore 虚拟机与节点过滤逻辑
 * 2. Stage 1/2 激活后：自动切入真实原生节点树与跨 App 状态机流程
 */

log("========== iAutoJS 示例脚本启动 ==========");
log("设备型号:", device.model, "iOS:", device.systemVersion);
log("逻辑分辨率(pt):", device.width, "x", device.height, "倍率:", device.scale);
log("当前进程 PID:", device.pid, "驱动激活状态:", device.driverActive);

// 1. 基础链式原生节点选择器演示（未激活时会返回空数组并给出提示）
const target = node()
  .type("Button")
  .textContains("允许")
  .visible(true)
  .maxDepth(20)
  .findOne(300);

if (target) {
  log("找到目标按钮:", target.text, JSON.stringify(target.bounds));
  target.click(2);
} else {
  log("未命中「允许」按钮（Stage 1 未激活时属正常现象）");
}

// 2. 推荐写法：状态机循环（不要写死 sleep 流水账！）
let round = 0;
while (!isStopped() && round < 3) {
  round += 1;
  log(`第 ${round} 轮状态巡检...`);

  // 演示：优先处理弹窗，再处理业务页面
  const closeBtn = node().textMatches("^(跳过|以后再说|知道了)$").findOne(100);
  if (closeBtn) {
    log("自动关闭弹窗:", closeBtn.text);
    closeBtn.click();
    sleep(300);
    continue;
  }

  sleep(250);
}

log("========== 示例脚本执行结束 ==========");
