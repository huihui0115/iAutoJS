/// <reference path="../types/iauto.d.ts" />

// TikTok Human-like Auto Warmup Demo (Compatible with iPhone 6s Plus / iPhone 7 / 16 Pro Max)
setOcrLang(["en-US"]);
tiktok.autoGuard();

status("Launching TikTok...");
if (tiktok.open(3500)) {
  for (let i = 1; i <= 20 && !isStopped(); i++) {
    status(`Warmup ${i}/20`);
    if (chance(0.15)) {
      // 15% quick skip
      tiktok.watch(1.5, 3);
    } else {
      // 85% organic watch + 12% random double-tap like
      tiktok.watch(6, 15);
      if (chance(0.12)) tiktok.like();
    }
    tiktok.next();
    sleepRandom(500, 950);
  }
}
status("Done");
