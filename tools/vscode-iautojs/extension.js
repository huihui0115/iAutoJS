const vscode = require("vscode");
const cp = require("child_process");
const fs = require("fs");
const http = require("http");
const path = require("path");

let outputChannel;
let runningProcess = null;
let usbStudioForwardProc = null;
let refreshDebounceTimer = null;
let statusItemDevice;
let statusItemProject;
let statusItemRun;
let statusItemPack;
let statusItemStop;

let projectTreeProvider;
let buildTreeProvider;
let toolsTreeProvider;
let fsWatcher = null;

function isValidFrameworkRoot(dirPath) {
  return Boolean(dirPath && fs.existsSync(path.join(dirPath, "tools", "iauto_cli.py")));
}

function buildUtf8PyEnv() {
  return Object.assign({}, process.env, {
    PYTHONUTF8: "1",
    PYTHONIOENCODING: "utf-8",
    NO_COLOR: "1"
  });
}

function resolveFrameworkRoot() {
  const configured = vscode.workspace.getConfiguration("iautojs").get("frameworkRoot");
  if (isValidFrameworkRoot(configured)) {
    return configured;
  }
  const folders = vscode.workspace.workspaceFolders || [];
  for (const f of folders) {
    const p = f.uri.fsPath;
    if (isValidFrameworkRoot(p)) {
      return p;
    }
  }
  // 读取打包 VSIX 时嵌入的真实框架安装路径（兼容空白窗口或打开任意外部脚本目录）
  const locJsonPath = path.join(__dirname, "framework_location.json");
  if (fs.existsSync(locJsonPath)) {
    try {
      const loc = JSON.parse(fs.readFileSync(locJsonPath, "utf8").replace(/^\uFEFF/, ""));
      if (isValidFrameworkRoot(loc.frameworkRoot)) {
        return loc.frameworkRoot;
      }
    } catch (_) {}
  }
  const bundledRoot = path.resolve(__dirname, "..", "..");
  if (isValidFrameworkRoot(bundledRoot)) {
    return bundledRoot;
  }
  // 常见磁盘兜底探测
  for (const cand of ["F:\\ios自动化", "D:\\ios自动化", "E:\\ios自动化", "C:\\ios自动化"]) {
    if (isValidFrameworkRoot(cand)) {
      return cand;
    }
  }
  return folders.length > 0 ? folders[0].uri.fsPath : bundledRoot;
}

function killProcessTree(proc) {
  if (!proc || !proc.pid) return;
  const pid = proc.pid;
  if (process.platform === "win32") {
    try {
      cp.execFile("taskkill", ["/PID", String(pid), "/T", "/F"], () => {});
    } catch (_) {
      try { proc.kill(); } catch (__) {}
    }
  } else {
    try { proc.kill("SIGTERM"); } catch (_) {}
  }
}

function probeHttpStatus(host, port, apiToken, timeoutMs = 1200) {
  return new Promise((resolve) => {
    if (!host || !port) return resolve(false);
    const headers = apiToken ? { "X-IAuto-Token": apiToken } : {};
    const req = http.get(
      { host, port, path: "/api/status", headers, timeout: timeoutMs },
      (res) => {
        let raw = "";
        res.setEncoding("utf8");
        res.on("data", (chunk) => { raw += chunk; });
        res.on("end", () => {
          if (res.statusCode !== 200) return resolve(false);
          try {
            const j = JSON.parse(raw);
            resolve(Boolean(j && typeof j.pid === "number"));
          } catch (_) {
            resolve(false);
          }
        });
      }
    );
    req.on("timeout", () => {
      req.destroy();
      resolve(false);
    });
    req.on("error", () => resolve(false));
  });
}

function getPythonAndCli(root) {
  const winVenvPy = path.join(root, ".venv", "Scripts", "python.exe");
  const unixVenvPy = path.join(root, ".venv", "bin", "python");
  const py = fs.existsSync(winVenvPy)
    ? winVenvPy
    : (fs.existsSync(unixVenvPy) ? unixVenvPy : "python");
  // 使用纯 ASCII 英文相对路径配合 cwd=root，彻底杜绝 Windows 中文目录名在启动器转发命令行时编码损坏
  const cliAbs = path.join(root, "tools", "iauto_cli.py");
  const cliRel = "tools/iauto_cli.py";
  return { py, cli: cliRel, cliAbs };
}

function encodeAsciiCliArgs(args) {
  const b64 = Buffer.from(JSON.stringify(args), "utf8").toString("base64");
  return ["tools/iauto_cli.py", "--b64-args", b64];
}

function readConnectionConfig(root) {
  const cfgPath = path.join(root, ".iauto", "connection.json");
  if (fs.existsSync(cfgPath)) {
    try {
      return JSON.parse(fs.readFileSync(cfgPath, "utf8").replace(/^\uFEFF/, ""));
    } catch (_) {}
  }
  return { mode: "auto", wifiHost: "", port: 8900, usbLocalPort: 18900, usbUdid: "", deviceLabel: "" };
}

function readDiscoveredCache(root) {
  const discPath = path.join(root, ".iauto", "discovered_devices.json");
  if (fs.existsSync(discPath)) {
    try {
      const obj = JSON.parse(fs.readFileSync(discPath, "utf8").replace(/^\uFEFF/, ""));
      return {
        usb: Array.isArray(obj.usb) ? obj.usb : [],
        wifi: Array.isArray(obj.wifi) ? obj.wifi : []
      };
    } catch (_) {}
  }
  return { usb: [], wifi: [] };
}

function findNearestProjectDir(startPath) {
  if (!startPath) return "";
  let cur = fs.existsSync(startPath) && fs.statSync(startPath).isDirectory()
    ? startPath
    : path.dirname(startPath);
  for (let i = 0; i < 6 && cur; i++) {
    if (fs.existsSync(path.join(cur, "project.json"))) {
      return cur;
    }
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  return "";
}

function getActiveProjectFolder(context) {
  const activeEditor = vscode.window.activeTextEditor;
  if (activeEditor && activeEditor.document && !activeEditor.document.isUntitled) {
    const detected = findNearestProjectDir(activeEditor.document.fileName);
    if (detected) return detected;
  }
  const saved = context.globalState.get("iautojs.activeProjectFolder", "");
  if (saved && fs.existsSync(path.join(saved, "project.json"))) {
    return saved;
  }
  const folders = vscode.workspace.workspaceFolders || [];
  for (const f of folders) {
    if (fs.existsSync(path.join(f.uri.fsPath, "project.json"))) {
      return f.uri.fsPath;
    }
  }
  return "";
}

function readProjectMeta(projectDir) {
  if (!projectDir) return null;
  const pFile = path.join(projectDir, "project.json");
  if (!fs.existsSync(pFile)) return null;
  try {
    const raw = fs.readFileSync(pFile, "utf8").replace(/^\uFEFF/, "");
    return JSON.parse(raw);
  } catch (_) {
    return null;
  }
}

function detectUsbUdid(root, py, preferredUdid = "") {
  return new Promise((resolve) => {
    cp.execFile(
      py,
      ["-m", "pymobiledevice3", "usbmux", "list"],
      { cwd: root, env: buildUtf8PyEnv(), timeout: 5000 },
      (err, stdout) => {
        if (err || !stdout) return resolve("");
        try {
          const list = JSON.parse(stdout);
          if (!Array.isArray(list) || list.length === 0) return resolve("");
          if (preferredUdid) {
            const matched = list.find((d) => String(d.UniqueDeviceID || "").toLowerCase() === preferredUdid.toLowerCase());
            if (matched) return resolve(String(matched.UniqueDeviceID));
          }
          const usbDev = list.find((d) => String(d.ConnectionType || "").toUpperCase() === "USB") || list[0];
          resolve(String(usbDev.UniqueDeviceID || ""));
        } catch (_) {
          resolve("");
        }
      }
    );
  });
}

function listJsFilesRecursive(dirPath, baseDir, out = []) {
  if (!fs.existsSync(dirPath)) return out;
  const excluded = new Set(["build", "dist", "node_modules", ".git", ".iauto", ".vscode"]);
  const entries = fs.readdirSync(dirPath, { withFileTypes: true });
  for (const ent of entries) {
    if (excluded.has(ent.name)) continue;
    const full = path.join(dirPath, ent.name);
    if (ent.isDirectory()) {
      listJsFilesRecursive(full, baseDir, out);
    } else if (ent.isFile() && ent.name.endsWith(".js")) {
      out.push({
        rel: path.relative(baseDir, full).replace(/\\/g, "/"),
        full
      });
    }
  }
  return out;
}

function countImageFiles(imagesDir) {
  if (!fs.existsSync(imagesDir)) return 0;
  const exts = new Set([".png", ".jpg", ".jpeg", ".webp"]);
  let count = 0;
  const walk = (d) => {
    for (const ent of fs.readdirSync(d, { withFileTypes: true })) {
      const full = path.join(d, ent.name);
      if (ent.isDirectory()) walk(full);
      else if (exts.has(path.extname(ent.name).toLowerCase())) count++;
    }
  };
  try { walk(imagesDir); } catch (_) {}
  return count;
}

function spawnCliStreaming(args, onExit) {
  const root = resolveFrameworkRoot();
  const { py, cliAbs } = getPythonAndCli(root);

  if (runningProcess) {
    killProcessTree(runningProcess);
    runningProcess = null;
  }

  outputChannel.show(true);
  if (!fs.existsSync(cliAbs)) {
    outputChannel.appendLine(`[错误] 未找到框架 CLI: ${cliAbs}，请在 VS Code 设置 iautojs.frameworkRoot 指定框架目录。`);
    return null;
  }
  const proc = cp.spawn(py, ["-X", "utf8", ...encodeAsciiCliArgs(args)], {
    cwd: root,
    env: buildUtf8PyEnv()
  });
  runningProcess = proc;

  proc.stdout.setEncoding("utf8");
  proc.stderr.setEncoding("utf8");
  proc.stdout.on("data", (chunk) => {
    outputChannel.append(chunk);
  });
  proc.stderr.on("data", (chunk) => {
    outputChannel.append(chunk);
  });
  proc.on("close", (code) => {
    if (runningProcess === proc) runningProcess = null;
    if (onExit) onExit(code);
  });
  return proc;
}

function execCliCapture(args) {
  return new Promise((resolve) => {
    const root = resolveFrameworkRoot();
    const { py, cliAbs } = getPythonAndCli(root);
    if (!fs.existsSync(cliAbs)) {
      return resolve({
        code: 1,
        stdout: "",
        stderr: `未找到 iAutoJS 框架目录 (${cliAbs})，请在 VS Code 设置中检查 iautojs.frameworkRoot`
      });
    }
    cp.execFile(
      py,
      ["-X", "utf8", ...encodeAsciiCliArgs(args)],
      { cwd: root, env: buildUtf8PyEnv(), maxBuffer: 12 * 1024 * 1024 },
      (err, stdout, stderr) => {
        resolve({ code: err ? (err.code || 1) : 0, stdout: stdout || "", stderr: stderr || "" });
      }
    );
  });
}

// ============================================================================
// 左侧活动栏可视化 TreeView 提供者
// ============================================================================

class SimpleActionItem extends vscode.TreeItem {
  constructor(label, description, iconName, commandId, args = [], collapsible = vscode.TreeItemCollapsibleState.None, children = null, iconColorId = "") {
    super(label, collapsible);
    this.description = description;
    this.tooltip = description ? `${label} — ${description}` : label;
    if (iconName) {
      this.iconPath = iconColorId
        ? new vscode.ThemeIcon(iconName, new vscode.ThemeColor(iconColorId))
        : new vscode.ThemeIcon(iconName);
    }
    if (commandId) {
      this.command = { command: commandId, title: label, arguments: args };
    }
    this.children = children;
  }
}

class ProjectTreeProvider {
  constructor(context) {
    this.context = context;
    this._onDidChangeTreeData = new vscode.EventEmitter();
    this.onDidChangeTreeData = this._onDidChangeTreeData.event;
  }

  refresh() {
    this._onDidChangeTreeData.fire();
  }

  getTreeItem(el) {
    return el;
  }

  getChildren(el) {
    if (el && el.children) {
      return el.children;
    }

    const items = [];
    items.push(
      new SimpleActionItem(
        "📂 选择文件夹载入工程",
        "空目录自动创建代码/图片/UI文件",
        "folder-opened",
        "iautojs.loadProjectFolder"
      )
    );

    const projDir = getActiveProjectFolder(this.context);
    const meta = readProjectMeta(projDir);
    if (!projDir || !meta) {
      items.push(
        new SimpleActionItem(
          "尚未载入脚本工程",
          "请点击上方选择或新建一个空文件夹",
          "info",
          "iautojs.loadProjectFolder"
        )
      );
      return items;
    }

    const projJsonPath = path.join(projDir, "project.json");
    const uiJsonPath = fs.existsSync(path.join(projDir, "ui", "ui.json"))
      ? path.join(projDir, "ui", "ui.json")
      : path.join(projDir, "ui.json");
    const imagesDir = path.join(projDir, "images");
    const imgCount = countImageFiles(imagesDir);
    const jsFiles = listJsFilesRecursive(projDir, projDir);

    items.push(
      new SimpleActionItem(
        `工程配置: #${meta.code || "1001"} ${meta.name || ""}`,
        `v${meta.version || "1.0.0"} (点击编辑编号)`,
        "gear",
        "iautojs.openFileInEditor",
        [projJsonPath]
      )
    );

    items.push(
      new SimpleActionItem(
        "手机 UI 参数界面 (ui.json)",
        "配置手机端多标签/开关/滑杆/多选",
        "symbol-interface",
        "iautojs.openFileInEditor",
        [uiJsonPath]
      )
    );

    items.push(
      new SimpleActionItem(
        `找图图片目录 (images/)`,
        `${imgCount} 张小图 · 点击打开文件夹放图`,
        "file-media",
        "iautojs.revealFolderInOS",
        [imagesDir]
      )
    );

    items.push(
      new SimpleActionItem(
        "⬇ 同步手机新截小图到 images/",
        "拉取 Web 拾取台保存的 .png 模板",
        "cloud-download",
        "iautojs.pullTemplatesToProject"
      )
    );

    const codeChildren = jsFiles.map((f) => {
      const isMain = f.rel === (meta.main || "src/main.js");
      return new SimpleActionItem(
        f.rel,
        isMain ? "主入口" : "JS模块",
        isMain ? "star-full" : "symbol-file",
        "iautojs.openFileInEditor",
        [f.full]
      );
    });

    items.push(
      new SimpleActionItem(
        `JS 代码模块 (${jsFiles.length} 个文件)`,
        path.basename(projDir),
        "code",
        null,
        [],
        vscode.TreeItemCollapsibleState.Expanded,
        codeChildren
      )
    );

    return items;
  }
}

class StaticActionTreeProvider {
  constructor(builderFn) {
    this.builderFn = builderFn;
    this._onDidChangeTreeData = new vscode.EventEmitter();
    this.onDidChangeTreeData = this._onDidChangeTreeData.event;
  }
  refresh() { this._onDidChangeTreeData.fire(); }
  getTreeItem(el) { return el; }
  getChildren(el) {
    if (el && el.children) return el.children;
    return this.builderFn();
  }
}

function formatCurrentTargetSummary(cfg) {
  const label = String(cfg.deviceLabel || "").trim();
  const mode = String(cfg.mode || "auto").toLowerCase();
  if (mode === "wifi" && cfg.wifiHost) {
    return {
      title: `当前手机: ${label || cfg.wifiHost}`,
      desc: `局域网 Wi-Fi (${cfg.wifiHost}:${cfg.port || 8900})`,
      statusBar: `Wi-Fi: ${label ? label.split(" ")[0] : cfg.wifiHost} (${cfg.wifiHost})`
    };
  }
  if (mode === "usb") {
    const shortUdid = cfg.usbUdid ? `${cfg.usbUdid.slice(0, 8)}…` : "自动首台";
    return {
      title: `当前手机: ${label || "USB 直连手机"}`,
      desc: `USB 有线直连 (${shortUdid})`,
      statusBar: `USB: ${label || shortUdid}`
    };
  }
  return {
    title: `当前手机: ${label || "自动切换 (USB优先)"}`,
    desc: cfg.wifiHost ? `插线走 USB · 拔线回退 ${cfg.wifiHost}` : "点击下方搜索局域网或 USB 手机",
    statusBar: label ? `自动: ${label}` : "自动(USB/Wi-Fi)"
  };
}

function isDiscoveredDeviceSelected(dev, cfg) {
  const mode = String(cfg.mode || "auto").toLowerCase();
  if (dev.type === "wifi" && mode === "wifi") {
    const cleanSaved = String(cfg.wifiHost || "").replace(/^\[|\]$/g, "");
    return Boolean(cleanSaved && cleanSaved === dev.ip);
  }
  if (dev.type === "usb" && mode === "usb") {
    if (cfg.usbUdid) {
      return cfg.usbUdid.toLowerCase() === String(dev.udid || "").toLowerCase();
    }
  }
  return false;
}

function buildDeviceAndToolsItems() {
  const root = resolveFrameworkRoot();
  const cfg = readConnectionConfig(root);
  const disc = readDiscoveredCache(root);
  const summary = formatCurrentTargetSummary(cfg);

  const items = [
    new SimpleActionItem(
      summary.title,
      summary.desc,
      "vm-running",
      "iautojs.deviceMenu",
      [],
      vscode.TreeItemCollapsibleState.None,
      null,
      "testing.iconPassed"
    ),
    new SimpleActionItem(
      "🔍 搜索局域网手机",
      "自动扫描同 Wi-Fi 下所有 iAutoJS 手机",
      "broadcast",
      "iautojs.searchLanPhones"
    ),
    new SimpleActionItem(
      "🔌 搜索 USB 手机",
      "自动扫描电脑 USB 插线的所有 iPhone",
      "plug",
      "iautojs.searchUsbPhones"
    )
  ];

  const allDevs = [...(disc.usb || []), ...(disc.wifi || [])];
  if (allDevs.length > 0) {
    const devChildren = allDevs.map((d) => {
      const selected = isDiscoveredDeviceSelected(d, cfg);
      const isUsb = d.type === "usb";
      const channelTag = isUsb ? "[USB]" : "[局域网]";
      const addrInfo = isUsb
        ? (d.udid ? `${d.udid.slice(0, 10)}…` : "USB")
        : `${d.ip}:${d.port || 8900}`;
      const stateInfo = d.driverActive
        ? "已激活"
        : (d.appRunning ? "App已开(待激活)" : "请打开App");
      const verInfo = d.iosVersion ? `iOS ${d.iosVersion} · ` : "";
      const desc = `${verInfo}${addrInfo} · ${stateInfo}${selected ? " (当前)" : ""}`;
      return new SimpleActionItem(
        `${channelTag} ${d.name || "iPhone"}`,
        desc,
        selected ? "pass-filled" : (isUsb ? "device-mobile" : "rss"),
        "iautojs.connectDiscoveredPhone",
        [d],
        vscode.TreeItemCollapsibleState.None,
        null,
        selected ? "testing.iconPassed" : ""
      );
    });

    items.push(
      new SimpleActionItem(
        `📱 已发现手机 (${allDevs.length} 台 · 点击切换)`,
        `USB ${disc.usb.length} 台 / 局域网 ${disc.wifi.length} 台`,
        "device-mobile",
        null,
        [],
        vscode.TreeItemCollapsibleState.Expanded,
        devChildren
      )
    );
  }

  items.push(
    new SimpleActionItem(
      "⌨️ 手动输入手机 IP 地址",
      "跨网段或异地组网 Wi-Fi IP 绑定",
      "rss",
      "iautojs.manualWifiInput"
    ),
    new SimpleActionItem(
      "⚡ USB 一键激活手机脱机驱动",
      "首次激活自动写入杀后台自激活凭证",
      "zap",
      "iautojs.usbActivateDriver"
    ),
    new SimpleActionItem(
      "🌐 打开 Web 投屏拾取台",
      "浏览器实时投屏、点选节点、框选截小图",
      "globe",
      "iautojs.openWebStudio"
    ),
    new SimpleActionItem(
      "📸 抓取真机截图与原生节点",
      "在 VS Code 右侧分屏查看节点树 (Alt+I)",
      "device-camera",
      "iautojs.inspectUI"
    ),
    new SimpleActionItem(
      "📖 打开 API 函数开发文档",
      "左树分类 + 单个函数实例速查",
      "book",
      "iautojs.openApiManual"
    )
  );

  return items;
}

// ============================================================================
// 状态栏与插件主入口
// ============================================================================

function refreshAllUI(context) {
  const root = resolveFrameworkRoot();
  const cfg = readConnectionConfig(root);
  const summary = formatCurrentTargetSummary(cfg);
  statusItemDevice.text = `$(zap) iAutoJS: ${summary.statusBar}`;

  const projDir = getActiveProjectFolder(context);
  const meta = readProjectMeta(projDir);
  if (meta) {
    statusItemProject.text = `$(folder-active) 工程 #${meta.code}: ${meta.name}`;
  } else {
    statusItemProject.text = `$(folder-opened) 载入iAutoJS工程`;
  }

  if (projectTreeProvider) projectTreeProvider.refresh();
  if (buildTreeProvider) buildTreeProvider.refresh();
  if (toolsTreeProvider) toolsTreeProvider.refresh();
}

async function connectToDiscoveredDevice(context, dev) {
  if (!dev || !dev.target) return;
  const label = `${dev.name || "iPhone"}${dev.iosVersion ? ` (iOS ${dev.iosVersion})` : ""}`;

  if (dev.type === "usb" && !dev.appRunning) {
    const act = await vscode.window.showWarningMessage(
      `检测到 USB 手机 [${label}]，但手机上尚未打开 iAutoJS（或尚未激活）。`,
      "⚡ 立即执行 USB 一键唤醒并激活",
      "仍然绑定此 USB 手机"
    );
    if (act === "⚡ 立即执行 USB 一键唤醒并激活") {
      outputChannel.show(true);
      outputChannel.appendLine(`\n[USB Activator] 正在唤醒并激活 ${label} (${dev.udid})...`);
      await execCliCapture(["connect", dev.target, "--label", label]).catch(() => {});
      refreshAllUI(context);
      spawnCliStreaming(["activate"], () => refreshAllUI(context));
      return;
    }
    if (!act) return;
  }

  outputChannel.show(true);
  outputChannel.appendLine(`\n[切换目标手机] 正在连接 ${dev.type === "usb" ? "USB" : "局域网"} 手机: ${label} -> ${dev.target} ...`);
  const res = await execCliCapture(["connect", dev.target, "--label", label]);
  outputChannel.appendLine(res.stdout || res.stderr);
  refreshAllUI(context);

  if (res.code === 0) {
    vscode.window.showInformationMessage(`✅ 已连接手机: ${label} [${dev.type === "usb" ? "USB直连" : dev.ip}]`);
  } else {
    vscode.window.showErrorMessage(`连接手机失败: ${res.stderr || res.stdout}`);
  }
}

async function runDeviceSearchInteractive(context, mode) {
  const isLan = mode === "lan";
  const flag = isLan ? "--lan" : "--usb";
  const title = isLan
    ? "🔍 正在自动扫描局域网内的 iAutoJS 手机..."
    : "🔌 正在扫描电脑 USB 连接的 iPhone...";

  const res = await vscode.window.withProgress(
    { location: vscode.ProgressLocation.Notification, title, cancellable: false },
    async () => execCliCapture(["discover", flag, "--json"])
  );

  refreshAllUI(context);

  let parsed = null;
  try {
    parsed = JSON.parse(res.stdout);
  } catch (_) {}

  if (!parsed || !parsed.ok) {
    outputChannel.show(true);
    outputChannel.appendLine(res.stderr || res.stdout || "扫描设备失败");
    vscode.window.showErrorMessage(`搜索手机失败: ${res.stderr || res.stdout}`);
    return;
  }

  const list = isLan ? (parsed.wifi || []) : (parsed.usb || []);
  outputChannel.appendLine(
    `\n[${isLan ? "搜索局域网手机" : "搜索 USB 手机"}] 共发现 ${list.length} 台手机。`
  );

  if (list.length === 0) {
    if (isLan) {
      const choice = await vscode.window.showWarningMessage(
        "未在当前局域网扫到运行中的手机（请确认手机与电脑在同一 Wi-Fi，且手机上已打开 iAutoJS）。",
        "手动输入手机 IP",
        "改搜 USB 手机"
      );
      if (choice === "手动输入手机 IP") {
        vscode.commands.executeCommand("iautojs.manualWifiInput");
      } else if (choice === "改搜 USB 手机") {
        vscode.commands.executeCommand("iautojs.searchUsbPhones");
      }
    } else {
      const choice = await vscode.window.showWarningMessage(
        "未检测到电脑 USB 插线的 iPhone（请检查数据线并在手机屏幕上点击『信任此电脑』）。",
        "改搜局域网手机"
      );
      if (choice === "改搜局域网手机") {
        vscode.commands.executeCommand("iautojs.searchLanPhones");
      }
    }
    return;
  }

  const quickItems = list.map((d) => {
    const isUsb = d.type === "usb";
    const stateTag = d.driverActive
      ? "🟢 驱动已激活"
      : (d.appRunning ? "🟡 App已开(未激活)" : "⚪ 请在手机打开 iAutoJS");
    return {
      label: `${isUsb ? "$(plug) [USB]" : "$(rss) [局域网]"} ${d.name || "iPhone"}${d.iosVersion ? ` (iOS ${d.iosVersion})` : ""}`,
      description: isUsb ? `UDID: ${d.udid}` : `IP: ${d.ip}:${d.port || 8900}`,
      detail: `${stateTag}${d.appVersion ? ` · iAutoJS v${d.appVersion} (Build ${d.buildNumber || ""})` : ""} — 点击立即绑定连接`,
      device: d
    };
  });

  const picked = await vscode.window.showQuickPick(quickItems, {
    title: isLan
      ? `🔍 局域网共搜到 ${list.length} 台手机（选择一台立即无线连接）`
      : `🔌 USB 共搜到 ${list.length} 台手机（选择一台立即有线直连）`,
    placeHolder: "点击选择目标手机（已同步保存在左侧『3. 真机连接』列表中，可随时点击秒切）"
  });

  if (picked && picked.device) {
    await connectToDiscoveredDevice(context, picked.device);
  }
}

function activate(context) {
  outputChannel = vscode.window.createOutputChannel("iAutoJS Console");

  projectTreeProvider = new ProjectTreeProvider(context);
  buildTreeProvider = new StaticActionTreeProvider(() => [
    new SimpleActionItem(
      "▶ 发送工程到手机运行",
      "局域网/USB直发调试 (Alt+R)",
      "play-circle",
      "iautojs.runProjectOnPhone"
    ),
    new SimpleActionItem(
      "■ 停止手机当前运行",
      "紧急终止主线程与全部子线程 (Alt+S)",
      "stop-circle",
      "iautojs.stopScript"
    ),
    new SimpleActionItem(
      "🩺 工程打包前静态体检",
      "查 JS 语法、UI 键名错配、缺图与闭包陷阱",
      "check-all",
      "iautojs.checkProject"
    ),
    new SimpleActionItem(
      "📦 打包加密脚本文件夹",
      "生成 build/<编号>/ 供放服务器下载",
      "package",
      "iautojs.packProject"
    ),
    new SimpleActionItem(
      "📲 安装加密包到手机列表",
      "局域网推送打包脚本进手机实测 UI",
      "device-mobile",
      "iautojs.installPackedToPhone"
    ),
    new SimpleActionItem(
      "☁️ 启动本机编号下载 & 云控服",
      "监听 :9100 供手机输编号下载与群控连接",
      "server-process",
      "iautojs.startLocalServer"
    ),
    new SimpleActionItem(
      "🖥️ 打开可视化云控群控大屏",
      "多机投屏墙 / 批量下发 / 远程过验证码 (:9100/admin)",
      "vm-active",
      "iautojs.openCloudAdmin"
    )
  ]);

  toolsTreeProvider = new StaticActionTreeProvider(() => buildDeviceAndToolsItems());

  vscode.window.registerTreeDataProvider("iautojs.projectView", projectTreeProvider);
  vscode.window.registerTreeDataProvider("iautojs.buildView", buildTreeProvider);
  vscode.window.registerTreeDataProvider("iautojs.toolsView", toolsTreeProvider);

  // 底部状态栏快捷按钮
  statusItemDevice = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 102);
  statusItemDevice.command = "iautojs.deviceMenu";
  statusItemDevice.tooltip = "搜索局域网手机 / 搜索 USB 手机 / 切换连接目标";
  statusItemDevice.show();

  statusItemProject = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 101);
  statusItemProject.command = "iautojs.loadProjectFolder";
  statusItemProject.tooltip = "点击选择文件夹载入脚本工程（空文件夹自动初始化代码/图片/UI目录）";
  statusItemProject.show();

  statusItemRun = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 100);
  statusItemRun.text = "$(play) 发送到手机运行";
  statusItemRun.command = "iautojs.runProjectOnPhone";
  statusItemRun.tooltip = "将当前多文件脚本工程直接通过局域网/USB 发送到手机运行 (Alt+R)";
  statusItemRun.show();

  statusItemPack = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 99);
  statusItemPack.text = "$(package) 打包脚本";
  statusItemPack.command = "iautojs.packProject";
  statusItemPack.tooltip = "将当前工程加密打包为 build/<编号>/ 文件夹（放服务器供手机输编号下载）";
  statusItemPack.show();

  statusItemStop = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 98);
  statusItemStop.text = "$(debug-stop) 停止";
  statusItemStop.command = "iautojs.stopScript";
  statusItemStop.tooltip = "紧急停止手机当前正在运行的脚本 (Alt+S)";
  statusItemStop.show();

  refreshAllUI(context);

  const triggerDebouncedRefresh = () => {
    if (refreshDebounceTimer) clearTimeout(refreshDebounceTimer);
    refreshDebounceTimer = setTimeout(() => {
      refreshDebounceTimer = null;
      refreshAllUI(context);
    }, 180);
  };
  context.subscriptions.push(vscode.window.onDidChangeActiveTextEditor(triggerDebouncedRefresh));
  fsWatcher = vscode.workspace.createFileSystemWatcher("**/*.{js,png,jpg,jpeg,webp,json}");
  fsWatcher.onDidCreate(triggerDebouncedRefresh);
  fsWatcher.onDidDelete(triggerDebouncedRefresh);
  fsWatcher.onDidChange((uri) => {
    if (uri && (uri.fsPath.endsWith("project.json") || uri.fsPath.endsWith("connection.json") || uri.fsPath.endsWith("discovered_devices.json"))) {
      triggerDebouncedRefresh();
    }
  });
  context.subscriptions.push(fsWatcher);

  // 搜索局域网手机 / 搜索 USB 手机 / 点击已发现手机秒切 / 手动输入 IP / USB 一键激活
  const cmdSearchLan = vscode.commands.registerCommand("iautojs.searchLanPhones", async () => {
    await runDeviceSearchInteractive(context, "lan");
  });

  const cmdSearchUsb = vscode.commands.registerCommand("iautojs.searchUsbPhones", async () => {
    await runDeviceSearchInteractive(context, "usb");
  });

  const cmdConnectDisc = vscode.commands.registerCommand("iautojs.connectDiscoveredPhone", async (dev) => {
    await connectToDiscoveredDevice(context, dev);
  });

  const cmdManualWifi = vscode.commands.registerCommand("iautojs.manualWifiInput", async () => {
    const ip = await vscode.window.showInputBox({
      prompt: "请输入手机端『云控与日志』页显示的局域网 Wi-Fi 地址",
      placeHolder: "例如 192.168.9.102 或 http://192.168.9.102:8900"
    });
    if (ip) {
      const r = await execCliCapture(["connect", ip.trim()]);
      outputChannel.show(true);
      outputChannel.appendLine(r.stdout || r.stderr);
      refreshAllUI(context);
      if (r.code === 0) {
        vscode.window.showInformationMessage(`✅ 已绑定无线手机: ${ip.trim()}`);
      } else {
        vscode.window.showErrorMessage(`连接失败: ${r.stderr || r.stdout}`);
      }
    }
  });

  const cmdUsbActivate = vscode.commands.registerCommand("iautojs.usbActivateDriver", async () => {
    outputChannel.show(true);
    outputChannel.appendLine("\n[USB Activator] 开始执行一键激活并同步永久自激活凭证...");
    spawnCliStreaming(["activate"], () => refreshAllUI(context));
  });

  // 1. 选择文件夹载入工程
  const cmdLoadFolder = vscode.commands.registerCommand("iautojs.loadProjectFolder", async () => {
    const picked = await vscode.window.showOpenDialog({
      canSelectFiles: false,
      canSelectFolders: true,
      canSelectMany: false,
      openLabel: "载入此脚本工程文件夹"
    });
    if (!picked || picked.length === 0) return;

    const folderPath = picked[0].fsPath;
    const hasProjJson = fs.existsSync(path.join(folderPath, "project.json"));

    let pkgCode = "1001";
    if (!hasProjJson) {
      const inputCode = await vscode.window.showInputBox({
        title: "初始化 iAutoJS 多文件脚本工程",
        prompt: "该文件夹尚无脚本工程，请输入脚本编号（后期放服务器后，手机输入该编号即可下载）",
        value: "1001",
        placeHolder: "例如: 1001"
      });
      if (inputCode === undefined) return;
      pkgCode = (inputCode.trim() || "1001");
    }

    const res = await execCliCapture(["project", "init", folderPath, "--code", pkgCode]);
    outputChannel.show(true);
    outputChannel.appendLine(res.stdout || res.stderr);
    if (res.code !== 0) {
      vscode.window.showErrorMessage(`载入工程失败: ${res.stderr || res.stdout}`);
      return;
    }

    await context.globalState.update("iautojs.activeProjectFolder", folderPath);
    await vscode.workspace.getConfiguration("iautojs").update("currentProjectFolder", folderPath, vscode.ConfigurationTarget.Global);
    refreshAllUI(context);

    const meta = readProjectMeta(folderPath) || { main: "src/main.js" };
    const mainFile = path.join(folderPath, meta.main || "src/main.js");
    if (fs.existsSync(mainFile)) {
      const doc = await vscode.workspace.openTextDocument(vscode.Uri.file(mainFile));
      await vscode.window.showTextDocument(doc, { preview: false });
    }
    vscode.window.showInformationMessage(`已载入脚本工程 #${(meta && meta.code) || pkgCode}: ${path.basename(folderPath)}`);
  });

  // 2. 局域网/USB 直接发送整个工程到手机运行
  const cmdRunProject = vscode.commands.registerCommand("iautojs.runProjectOnPhone", async () => {
    await vscode.workspace.saveAll(false);
    const projDir = getActiveProjectFolder(context);
    if (!projDir) {
      const choice = await vscode.window.showWarningMessage(
        "尚未载入脚本工程文件夹！请选择一个文件夹载入工程后再运行。",
        "选择文件夹载入工程"
      );
      if (choice) {
        vscode.commands.executeCommand("iautojs.loadProjectFolder");
      }
      return;
    }
    const meta = readProjectMeta(projDir) || {};
    outputChannel.appendLine(`\n==================== ▶ 发送工程到手机运行: #${meta.code || ""} ${meta.name || path.basename(projDir)} ====================`);
    spawnCliStreaming(["project", "run", projDir, "--wait", "600"]);
  });

  // 3. Alt+R 智能运行
  const cmdRunSmart = vscode.commands.registerCommand("iautojs.runCurrentFile", async () => {
    await vscode.workspace.saveAll(false);
    const projDir = getActiveProjectFolder(context);
    if (projDir) {
      return vscode.commands.executeCommand("iautojs.runProjectOnPhone");
    }
    const editor = vscode.window.activeTextEditor;
    if (!editor) {
      return vscode.commands.executeCommand("iautojs.loadProjectFolder");
    }
    const filePath = editor.document.fileName;
    outputChannel.appendLine(`\n==================== ▶ 单文件运行: ${path.basename(filePath)} ====================`);
    spawnCliStreaming(["run", filePath, "--wait", "600"]);
  });

  // 4. 停止手机运行
  const cmdStop = vscode.commands.registerCommand("iautojs.stopScript", async () => {
    if (runningProcess) {
      killProcessTree(runningProcess);
      runningProcess = null;
    }
    const res = await execCliCapture(["stop"]);
    outputChannel.appendLine(res.stdout || res.stderr || "■ 已发送停止指令");
    vscode.window.setStatusBarMessage("iAutoJS: 已向手机发送停止信号", 2500);
  });

  const diagCollection = vscode.languages.createDiagnosticCollection("iautojs-check");

  const cmdCheckProject = vscode.commands.registerCommand("iautojs.checkProject", async () => {
    await vscode.workspace.saveAll(false);
    const projDir = getActiveProjectFolder(context);
    if (!projDir) {
      vscode.window.showWarningMessage("请先点击『选择文件夹载入工程』载入要体检的脚本文件夹！");
      return;
    }
    outputChannel.show(true);
    outputChannel.appendLine(`\n[静态体检] 正在检查工程: ${projDir} ...`);
    const res = await execCliCapture(["project", "check", projDir, "--json"]);
    diagCollection.clear();
    try {
      const parsed = JSON.parse(res.stdout || "{}");
      const map = new Map();
      const pushDiag = (text, sev) => {
        const m = String(text).match(/\]\s+([^\s:]+\.js)\b/);
        if (!m) return;
        const absFile = path.join(projDir, m[1]);
        const uriKey = absFile.toLowerCase();
        if (!map.has(uriKey)) map.set(uriKey, { uri: vscode.Uri.file(absFile), list: [] });
        map.get(uriKey).list.push(new vscode.Diagnostic(new vscode.Range(0, 0, 0, 120), String(text), sev));
      };
      (parsed.errors || []).forEach(e => pushDiag(e, vscode.DiagnosticSeverity.Error));
      (parsed.warnings || []).forEach(w => pushDiag(w, vscode.DiagnosticSeverity.Warning));
      map.forEach(entry => diagCollection.set(entry.uri, entry.list));
      outputChannel.appendLine(JSON.stringify(parsed, null, 2));
      if (parsed.ok) {
        if ((parsed.warnings || []).length > 0) {
          vscode.window.showWarningMessage(`静态体检无阻断错误，发现 ${parsed.warnings.length} 条提醒（已标注波浪线）。`);
        } else {
          vscode.window.showInformationMessage("✅ 工程静态体检全部通过，可直接调试或打包！");
        }
      } else {
        vscode.window.showErrorMessage(`静态体检发现 ${(parsed.errors || []).length} 项错误（已标注红波浪线）。`);
      }
    } catch (_) {
      outputChannel.appendLine(res.stdout || res.stderr);
      if (res.code !== 0) {
        vscode.window.showErrorMessage("工程静态体检发现错误，请在 iAutoJS Console 面板查看详情。");
      }
    }
  });

  const cmdEvalSelection = vscode.commands.registerCommand("iautojs.evalSelection", async () => {
    const editor = vscode.window.activeTextEditor;
    if (!editor || editor.selection.isEmpty) {
      vscode.window.showWarningMessage("请先选中一段要执行测试的 JavaScript 代码。");
      return;
    }
    const snippet = editor.document.getText(editor.selection).trim();
    if (!snippet) return;
    outputChannel.show(true);
    outputChannel.appendLine(`\n[Eval 单步] >>> ${snippet.slice(0, 120)}`);
    const res = await execCliCapture(["eval", snippet]);
    outputChannel.appendLine(res.stdout || res.stderr);
  });

  // 5. 一键打包加密脚本文件夹 (build/<编号>/)
  const cmdPack = vscode.commands.registerCommand("iautojs.packProject", async () => {
    await vscode.workspace.saveAll(false);
    const projDir = getActiveProjectFolder(context);
    if (!projDir) {
      vscode.window.showWarningMessage("请先点击『选择文件夹载入工程』载入要打包的脚本文件夹！");
      return;
    }
    outputChannel.show(true);
    outputChannel.appendLine(`\n[打包脚本] 正在加密打包工程: ${projDir} ...`);
    const res = await execCliCapture(["project", "pack", projDir]);
    outputChannel.appendLine(res.stdout || res.stderr);
    if (res.code !== 0) {
      vscode.window.showErrorMessage(`打包失败: ${res.stderr || res.stdout}`);
      return;
    }
    const meta = readProjectMeta(projDir) || { code: "1001" };
    const outDir = path.join(projDir, "build", String(meta.code || "1001"));
    const action = await vscode.window.showInformationMessage(
      `✅ 已打包加密脚本文件夹 #${meta.code}（可直接放服务器供手机输编号下载，手机不可查看/编辑源码）！`,
      "打开打包文件夹",
      "安装到当前手机测试"
    );
    if (action === "打开打包文件夹" && fs.existsSync(outDir)) {
      vscode.commands.executeCommand("revealFileInOS", vscode.Uri.file(outDir));
    } else if (action === "安装到当前手机测试") {
      vscode.commands.executeCommand("iautojs.installPackedToPhone");
    }
  });

  // 6. 将加密打包好的脚本直接通过局域网/USB 安装进手机脚本列表
  const cmdInstallPkg = vscode.commands.registerCommand("iautojs.installPackedToPhone", async () => {
    await vscode.workspace.saveAll(false);
    const projDir = getActiveProjectFolder(context);
    if (!projDir) {
      vscode.window.showWarningMessage("请先载入脚本工程文件夹！");
      return;
    }
    outputChannel.show(true);
    outputChannel.appendLine(`\n[安装加密包] 正在加密打包并推送安装到手机...`);
    const res = await execCliCapture(["project", "install", projDir]);
    outputChannel.appendLine(res.stdout || res.stderr);
    if (res.code === 0) {
      const meta = readProjectMeta(projDir) || {};
      vscode.window.showInformationMessage(`已将加密包 #${meta.code || ""} 安装进手机『脚本中心』！`);
    } else {
      vscode.window.showErrorMessage(`安装失败: ${res.stderr || res.stdout}`);
    }
  });

  // 7. 一键启动本机脚本包编号下载 & 云控测试服务器 (:9100)
  const cmdStartServer = vscode.commands.registerCommand("iautojs.startLocalServer", async () => {
    const root = resolveFrameworkRoot();
    const { py } = getPythonAndCli(root);
    const exec = new vscode.ProcessExecution(py, ["-X", "utf8", "tools/cloud_server_demo.py", "--port", "9100"], {
      cwd: root,
      env: { PYTHONUTF8: "1", PYTHONIOENCODING: "utf-8" }
    });
    const task = new vscode.Task(
      { type: "iautojs", action: "cloud-server" },
      vscode.TaskScope.Workspace,
      "iAutoJS 脚本包下载服务器 (:9100)",
      "iAutoJS",
      exec
    );
    task.presentationOptions = {
      reveal: vscode.TaskRevealKind.Always,
      panel: vscode.TaskPanelKind.Dedicated,
      focus: true
    };
    await vscode.tasks.executeTask(task);
    const act = await vscode.window.showInformationMessage(
      "已启动本机脚本包 & 云控群控服务器 (:9100)！",
      "打开可视化群控大屏 (:9100/admin)"
    );
    if (act) {
      vscode.env.openExternal(vscode.Uri.parse("http://127.0.0.1:9100/admin"));
    }
  });

  const cmdCloudAdmin = vscode.commands.registerCommand("iautojs.openCloudAdmin", async () => {
    vscode.env.openExternal(vscode.Uri.parse("http://127.0.0.1:9100/admin"));
  });

  // 8. 打开新版左树单函数 API 开发手册
  const cmdManual = vscode.commands.registerCommand("iautojs.openApiManual", async () => {
    const root = resolveFrameworkRoot();
    const htmlManual = path.join(root, "docs", "API_MANUAL.html");
    if (fs.existsSync(htmlManual)) {
      vscode.env.openExternal(vscode.Uri.file(htmlManual));
    } else {
      vscode.window.showWarningMessage("未找到 docs/API_MANUAL.html 开发手册文件。");
    }
  });

  // 9. 一键抓屏与节点快照并在 VS Code 分屏预览
  const cmdInspect = vscode.commands.registerCommand("iautojs.inspectUI", async () => {
    outputChannel.show(true);
    outputChannel.appendLine("\n[抓屏快照] 正在抓取真机高清截图与可见原生节点树...");
    const res = await execCliCapture(["inspect", "--ocr"]);
    if (res.code !== 0) {
      outputChannel.appendLine(res.stderr || res.stdout);
      vscode.window.showErrorMessage("抓取失败，请确认手机已连接并打开 iAutoJS。");
      return;
    }

    const root = resolveFrameworkRoot();
    const snapTxtPath = path.join(root, ".iauto", "latest_inspect.txt");
    fs.mkdirSync(path.dirname(snapTxtPath), { recursive: true });
    fs.writeFileSync(snapTxtPath, res.stdout, "utf8");

    const imgPath = path.join(root, ".iauto", "latest_screen.jpg");
    if (fs.existsSync(imgPath)) {
      await vscode.commands.executeCommand("vscode.open", vscode.Uri.file(imgPath), vscode.ViewColumn.Beside);
    }
    const doc = await vscode.workspace.openTextDocument(vscode.Uri.file(snapTxtPath));
    await vscode.window.showTextDocument(doc, { viewColumn: vscode.ViewColumn.Beside, preview: true });
  });

  // 10. 打开浏览器 Web 拾取台
  const cmdWebStudio = vscode.commands.registerCommand("iautojs.openWebStudio", async () => {
    const root = resolveFrameworkRoot();
    const cfg = readConnectionConfig(root);
    const savedToken = String(cfg.apiToken || "").trim();
    const usbLocalPort = Number(cfg.usbLocalPort || 18900);
    const preferredUdid = String(cfg.usbUdid || "").trim();

      const r = await execCliCapture(["status"]);
      try {
        const st = JSON.parse(r.stdout);
        const tok = String(st.apiToken || savedToken || "").trim();
        const httpPort = Number(st.httpPort || 8900);

        if (cfg.mode !== "usb" && st.wifiIP && st.wifiIP !== "127.0.0.1") {
          const wifiOk = await probeHttpStatus(st.wifiIP, httpPort, tok, 1200);
          if (wifiOk) {
            vscode.env.openExternal(vscode.Uri.parse(`http://${st.wifiIP}:${httpPort}`));
            return;
          }
        }

        let usbOk = await probeHttpStatus("127.0.0.1", usbLocalPort, tok, 600);
        if (!usbOk) {
          const { py } = getPythonAndCli(root);
          const udid = await detectUsbUdid(root, py, preferredUdid);
          if (preferredUdid && !udid) {
            vscode.window.showErrorMessage(`未检测到绑定的 USB 手机 (UDID: ${preferredUdid})，请插好数据线重试。`);
            return;
          }
          if (usbStudioForwardProc) {
            killProcessTree(usbStudioForwardProc);
            usbStudioForwardProc = null;
          }
          const fwdArgs = ["-X", "utf8", "-m", "pymobiledevice3", "usbmux", "forward"];
          if (udid) fwdArgs.push("--udid", udid);
          fwdArgs.push(String(usbLocalPort), String(httpPort));
          usbStudioForwardProc = cp.spawn(py, fwdArgs, { cwd: root, env: buildUtf8PyEnv(), stdio: "ignore" });
          usbStudioForwardProc.on("exit", () => { usbStudioForwardProc = null; });
          for (let i = 0; i < 10; i++) {
            await new Promise((res) => setTimeout(res, 250));
            usbOk = await probeHttpStatus("127.0.0.1", usbLocalPort, tok, 500);
            if (usbOk) break;
          }
        }
        if (!usbOk) {
          vscode.window.showErrorMessage("无法建立 USB 转发到手机 Web Studio (:8900)，请确认手机已打开 iAutoJS 并重试。");
          return;
        }
        vscode.env.openExternal(vscode.Uri.parse(`http://127.0.0.1:${usbLocalPort}`));
      } catch (_) {
        vscode.window.showWarningMessage("尚未连通手机，请先点击『搜索局域网手机』或『搜索 USB 手机』连接一台设备！");
      }
  });

  // 10b. 同步找图小图
  const cmdPullTemplates = vscode.commands.registerCommand("iautojs.pullTemplatesToProject", async () => {
    const projDir = getActiveProjectFolder(context);
    if (!projDir) {
      vscode.window.showWarningMessage("请先载入脚本工程文件夹！");
      return;
    }
    outputChannel.show(true);
    outputChannel.appendLine(`\n[同步找图小图] 正在从手机 templates/ 拉取新截小图到 ${path.join(projDir, "images")} ...`);
    const res = await execCliCapture(["template", "pull", projDir]);
    outputChannel.appendLine(res.stdout || res.stderr);
    refreshAllUI(context);
    if (res.code === 0) {
      vscode.window.showInformationMessage("已将手机上的找图小图同步到当前工程 images/ 文件夹！");
    } else {
      vscode.window.showErrorMessage(`同步小图失败: ${res.stderr || res.stdout}`);
    }
  });

  // 11. 设备管理总菜单（状态栏点击或当前手机项点击触发）
  const cmdMenu = vscode.commands.registerCommand("iautojs.deviceMenu", async () => {
    const pick = await vscode.window.showQuickPick([
      { label: "$(broadcast) 🔍 搜索局域网手机 (Wi-Fi 自动扫描)", id: "scan_lan", detail: "自动扫描同 Wi-Fi 下所有打开 iAutoJS 的手机，点击直接无线连接" },
      { label: "$(plug) 🔌 搜索 USB 手机 (有线多机扫描)", id: "scan_usb", detail: "自动扫描电脑 USB 插线的所有 iPhone，支持多台 USB 手机点击秒切" },
      { label: "$(rss) ⌨️ 手动输入手机局域网 IP...", id: "wifi", detail: "手动输入跨网段或异地组网 IP 地址（如 192.168.9.102）" },
      { label: "$(sync) 🔄 自动切换模式 (插线优先 USB / 拔线回退 Wi-Fi)", id: "auto", detail: "恢复默认自动双通道无感回退模式" },
      { label: "$(zap) ⚡ USB 一键激活手机脱机驱动", id: "activate", detail: "插线一键挂载 DDI 并自动将永久自激活凭证写入手机（杀后台重开自动激活）" },
      { label: "$(globe) 🌐 打开可视化 Web 投屏拾取台", id: "studio", detail: "在浏览器打开实时投屏、点选原生节点、框选截找图小图" },
      { label: "$(info) ℹ️ 查看当前真机详细状态 JSON", id: "status", detail: "查看手机型号、VPN 状态、内存占用、前台包名与驱动状态" }
    ], { placeHolder: "选择 iAutoJS 真机搜索、连接切换或激活操作" });

    if (!pick) return;

    if (pick.id === "scan_lan") {
      await runDeviceSearchInteractive(context, "lan");
    } else if (pick.id === "scan_usb") {
      await runDeviceSearchInteractive(context, "usb");
    } else if (pick.id === "auto") {
      const r = await execCliCapture(["connect", "auto"]);
      outputChannel.show(true);
      outputChannel.appendLine(r.stdout || r.stderr);
      refreshAllUI(context);
    } else if (pick.id === "wifi") {
      vscode.commands.executeCommand("iautojs.manualWifiInput");
    } else if (pick.id === "activate") {
      vscode.commands.executeCommand("iautojs.usbActivateDriver");
    } else if (pick.id === "studio") {
      vscode.commands.executeCommand("iautojs.openWebStudio");
    } else if (pick.id === "status") {
      const r = await execCliCapture(["status"]);
      outputChannel.show(true);
      outputChannel.appendLine(r.stdout || r.stderr);
    }
  });

  const cmdOpenFile = vscode.commands.registerCommand("iautojs.openFileInEditor", async (targetPath) => {
    if (!targetPath || !fs.existsSync(targetPath)) {
      vscode.window.showWarningMessage(`文件不存在: ${targetPath}`);
      return;
    }
    const doc = await vscode.workspace.openTextDocument(vscode.Uri.file(targetPath));
    await vscode.window.showTextDocument(doc, { preview: false });
  });

  const cmdRevealDir = vscode.commands.registerCommand("iautojs.revealFolderInOS", async (dirPath) => {
    if (!dirPath) return;
    fs.mkdirSync(dirPath, { recursive: true });
    vscode.commands.executeCommand("revealFileInOS", vscode.Uri.file(dirPath));
  });

  const cmdRefresh = vscode.commands.registerCommand("iautojs.refreshSidebar", () => {
    refreshAllUI(context);
  });

  context.subscriptions.push(
    outputChannel,
    diagCollection,
    statusItemDevice, statusItemProject, statusItemRun, statusItemPack, statusItemStop,
    cmdSearchLan, cmdSearchUsb, cmdConnectDisc, cmdManualWifi, cmdUsbActivate,
    cmdLoadFolder, cmdRunProject, cmdRunSmart, cmdStop, cmdCheckProject, cmdEvalSelection, cmdPack, cmdInstallPkg,
    cmdStartServer, cmdCloudAdmin, cmdManual, cmdInspect, cmdWebStudio, cmdPullTemplates, cmdMenu,
    cmdOpenFile, cmdRevealDir, cmdRefresh
  );
}

function deactivate() {
  if (refreshDebounceTimer) {
    clearTimeout(refreshDebounceTimer);
    refreshDebounceTimer = null;
  }
  if (runningProcess) {
    killProcessTree(runningProcess);
    runningProcess = null;
  }
  if (usbStudioForwardProc) {
    killProcessTree(usbStudioForwardProc);
    usbStudioForwardProc = null;
  }
}

module.exports = { activate, deactivate };
