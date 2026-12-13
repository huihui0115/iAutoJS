// 核心自动化业务子模块 (src/tasks/warmup.js)
exports.runWarmupTask = function (cfg) {
  tiktok.autoGuard();

  // 启动一个后台子线程并发执行状态监控或素材预准备
  const bgWorker = threads.start(function () {
    threads.setShared("workerStartedAt", Date.now());
    log("[子线程] 后台并发工作线程已就绪");
  });
  if (bgWorker) bgWorker.join(1500);

  if (!cfg.launchTikTok) {
    toast("多模块工程调通！(可在 UI 参数中开启自动启动 TikTok)");
    return;
  }

  ensureCountry(cfg.country || "US");
  startApp("tiktok", 3500);

  const total = Math.max(1, Number(cfg.maxCount || 20));
  for (let i = 1; i <= total && !isStopped(); i++) {
    toast("正在刷第 " + i + "/" + total + " 条视频");
    tiktok.watch(6, 14);
    if (chance(Number(cfg.likeRate || 0.15))) {
      tiktok.like();
    }
    tiktok.next();

    // 检测 30 秒内页面是否有变化，防黑屏卡死
    if (!waitPageChange(30000)) {
      toast("页面 30 秒无变化，正在重启 TikTok！");
      restartApp("tiktok", 3500);
    }
  }
  toast("全部任务执行完成！");
};
