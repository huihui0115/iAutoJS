// Standard VS Code Workspace Script (Full IntelliSense from jsconfig.json + types/iauto.d.ts)
const { preflight } = require("./helpers/tiktok_guard");

const cfg = defineConfig({
  targetCountry: "",   // Set e.g. "US" or ["US", "GB"] to enforce proxy country before opening TikTok
  maxVideos: 25,
  likeChance: 0.14,
  commentChance: 0.0
});

preflight(cfg.targetCountry);

status("Starting TikTok Flow");
if (tiktok.open()) {
  let watched = 0;

  runFlow([
    {
      name: "Dismiss Login Sheet",
      when: () => exists("Sign up for TikTok"),
      action: () => { clickAny(["Skip", "Not now", "Close"]) || back(); }
    },
    {
      name: "Watch For You Feed",
      when: () => true,
      action: () => {
        watched++;
        status(`Video ${watched}/${cfg.maxVideos}`);

        if (chance(0.15)) {
          tiktok.watch(1.5, 3);
        } else {
          tiktok.watch(6, 15);
          if (chance(cfg.likeChance)) tiktok.like();
          if (cfg.commentChance > 0 && chance(cfg.commentChance)) {
            tiktok.comment("{Awesome|Love this|So cool} {video|clip}! {🔥|❤️|👏}");
            sleepRandom(800, 1400);
            back();
          }
        }

        if (watched >= cfg.maxVideos) return "DONE";
        tiktok.next();
      }
    }
  ], {
    maxSteps: cfg.maxVideos + 20,
    stuckTimeoutMs: 45000,
    onStuck: () => tiktok.restart()
  });
}

status("Task Completed");
