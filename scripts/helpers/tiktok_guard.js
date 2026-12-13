// Modular helper example: reusable proxy & popup preflight check
exports.preflight = function (expectedCountry) {
  setOcrLang(["en-US"]);
  tiktok.autoGuard();
  if (expectedCountry) {
    const info = ensureCountry(expectedCountry);
    log(`[Preflight] Proxy verified: ${info.ip} (${info.country})`);
  }
};
