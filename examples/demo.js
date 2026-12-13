/// <reference path="../types/iauto.d.ts" />

// iAutoJS v0.2.0 跨 App 原生节点树 + 弹窗守护 + Vision OCR 混合实战示例
pip.setStatus("初始化跨 App 任务");
log("设备:", device.model, "iOS:", device.systemVersion, "分辨率(pt):", device.width + "x" + device.height);

// 1. 注册全局系统弹窗自动守护（在 sleep / findOne 等待期间自动巡检触发）
watcher.register("权限弹窗自动允许", node().type("Button").textContains("允许"), (btn) => {
  log("[Watcher] 自动放行系统弹窗:", btn.text);
  btn.click(2);
});

// 2. 跨进程启动系统『设置』
if (app.launch("com.apple.Preferences")) {
  sleep(1200);
  pip.setStatus("定位『通用』菜单");

  const general = node().textContains("通用").findOne(3000) || node().textContains("General").findOne(1000);
  if (general) {
    log("找到原生节点:", general.type, general.text, "父节点:", general.parent()?.type);
    general.click(2);
    sleep(1000);
  } else {
    // 3. 混合视觉兜底：若遇到自绘视图无节点，直接调用 Apple Vision 硬件加速 OCR 点击文字
    log("原生节点未在首屏命中，尝试 Vision OCR 视觉定位...");
    ocr.clickText("通用", 2000);
  }
}

pip.setStatus("演示完成");
