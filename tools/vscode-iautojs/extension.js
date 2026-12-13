const vscode = require("vscode");
const cp = require("child_process");
const fs = require("fs");
const path = require("path");

let outputChannel;
let runningProcess = null;
let statusItemDevice;
let statusItemRun;
let statusItemStop;
let statusItemSnap;

function resolveFrameworkRoot() {
  const folders = vscode.workspace.workspaceFolders || [];
  for (const f of folders) {
    const p = f.uri.fsPath;
    if (fs.existsSync(path.join(p, "tools", "iauto_cli.py"))) {
      return p;
    }
  }
  const configured = vscode.workspace.getConfiguration("iautojs").get("frameworkRoot");
  if (configured && fs.existsSync(path.join(configured, "tools", "iauto_cli.py"))) {
    return configured;
  }
  const bundledRoot = path.resolve(__dirname, "..", "..");
  if (fs.existsSync(path.join(bundledRoot, "tools", "iauto_cli.py"))) {
    return bundledRoot;
  }
  return "f:\\ios自动化";
}

function getPythonAndCli(root) {
  const winVenvPy = path.join(root, ".venv", "Scripts", "python.exe");
  const unixVenvPy = path.join(root, ".venv", "bin", "python");
  const py = fs.existsSync(winVenvPy)
    ? winVenvPy
    : (fs.existsSync(unixVenvPy) ? unixVenvPy : "python");
  const cli = path.join(root, "tools", "iauto_cli.py");
  return { py, cli };
}

function spawnCliStreaming(args, onExit) {
  const root = resolveFrameworkRoot();
  const { py, cli } = getPythonAndCli(root);

  if (runningProcess) {
    try { runningProcess.kill(); } catch (_) {}
    runningProcess = null;
  }

  outputChannel.show(true);
  const proc = cp.spawn(py, [cli, ...args], {
    cwd: root,
    env: Object.assign({}, process.env, { PYTHONIOENCODING: "utf-8" })
  });
  runningProcess = proc;

  proc.stdout.on("data", (chunk) => {
    outputChannel.append(chunk.toString("utf8"));
  });
  proc.stderr.on("data", (chunk) => {
    outputChannel.append(chunk.toString("utf8"));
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
    const { py, cli } = getPythonAndCli(root);
    cp.execFile(
      py,
      [cli, ...args],
      { cwd: root, env: Object.assign({}, process.env, { PYTHONIOENCODING: "utf-8" }), maxBuffer: 8 * 1024 * 1024 },
      (err, stdout, stderr) => {
        resolve({ code: err ? (err.code || 1) : 0, stdout: stdout || "", stderr: stderr || "" });
      }
    );
  });
}

async function refreshDeviceBadge() {
  const root = resolveFrameworkRoot();
  const cfgPath = path.join(root, ".iauto", "connection.json");
  let modeLabel = "Auto(USB/Wi-Fi)";
  if (fs.existsSync(cfgPath)) {
    try {
      const cfg = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
      if (cfg.mode === "wifi" && cfg.wifiHost) {
        modeLabel = `Wi-Fi(${cfg.wifiHost})`;
      } else if (cfg.mode === "usb") {
        modeLabel = "USB";
      }
    } catch (_) {}
  }
  statusItemDevice.text = `$(zap) iAutoJS: ${modeLabel}`;
}

function activate(context) {
  outputChannel = vscode.window.createOutputChannel("iAutoJS Console");

  statusItemDevice = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 100);
  statusItemDevice.command = "iautojs.deviceMenu";
  statusItemDevice.tooltip = "iAutoJS 设备连接、USB一键激活与可视化 Web Studio";
  statusItemDevice.show();

  statusItemRun = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 99);
  statusItemRun.text = "$(play) Run iPhone";
  statusItemRun.command = "iautojs.runCurrentFile";
  statusItemRun.tooltip = "推送当前 JS 脚本到 iPhone 运行 (Alt+R)";
  statusItemRun.show();

  statusItemStop = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 98);
  statusItemStop.text = "$(debug-stop) Stop";
  statusItemStop.command = "iautojs.stopScript";
  statusItemStop.tooltip = "紧急停止 iPhone 当前运行的脚本 (Alt+S)";
  statusItemStop.show();

  statusItemSnap = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 97);
  statusItemSnap.text = "$(device-camera) Snap UI";
  statusItemSnap.command = "iautojs.inspectUI";
  statusItemSnap.tooltip = "抓取当前真机高清截图与原生节点树到 VS Code (Alt+I)";
  statusItemSnap.show();

  refreshDeviceBadge();

  // 1. 运行当前脚本
  const cmdRun = vscode.commands.registerCommand("iautojs.runCurrentFile", async () => {
    const editor = vscode.window.activeTextEditor;
    if (!editor) {
      vscode.window.showWarningMessage("请先在编辑器中打开一个 .js 脚本文件！");
      return;
    }
    await editor.document.save();
    const filePath = editor.document.fileName;
    outputChannel.appendLine(`\n==================== ▶ Run: ${path.basename(filePath)} ====================`);
    spawnCliStreaming(["run", filePath, "--wait", "600"]);
  });

  // 2. 停止脚本
  const cmdStop = vscode.commands.registerCommand("iautojs.stopScript", async () => {
    if (runningProcess) {
      try { runningProcess.kill(); } catch (_) {}
      runningProcess = null;
    }
    const res = await execCliCapture(["stop"]);
    outputChannel.appendLine(res.stdout || res.stderr || "■ 已发送停止指令");
    vscode.window.setStatusBarMessage("iAutoJS: 已发送停止信号", 2500);
  });

  // 3. 一键抓屏与节点快照并在 VS Code 分屏预览
  const cmdInspect = vscode.commands.registerCommand("iautojs.inspectUI", async () => {
    outputChannel.show(true);
    outputChannel.appendLine("\n[Snap UI] 正在抓取真机屏幕截图与可见原生节点树...");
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

  // 4. 部署脚本到手机本地脱机库
  const cmdDeploy = vscode.commands.registerCommand("iautojs.deployScript", async () => {
    const editor = vscode.window.activeTextEditor;
    if (!editor) {
      vscode.window.showWarningMessage("请先打开要部署的 .js 脚本文件！");
      return;
    }
    await editor.document.save();
    const filePath = editor.document.fileName;
    const res = await execCliCapture(["deploy", filePath]);
    outputChannel.show(true);
    outputChannel.appendLine(res.stdout || res.stderr);
    if (res.code === 0) {
      vscode.window.showInformationMessage(`已部署至手机脱机脚本库: ${path.basename(filePath)}`);
    } else {
      vscode.window.showErrorMessage(`部署失败: ${res.stderr}`);
    }
  });

  // 5. 设备管理快捷菜单
  const cmdMenu = vscode.commands.registerCommand("iautojs.deviceMenu", async () => {
    const pick = await vscode.window.showQuickPick([
      { label: "$(plug) Auto / USB 免配 IP 模式", id: "auto", detail: "插线优先走 USB 零延迟转发，拔线自动回退上次记录的 Wi-Fi IP" },
      { label: "$(rss) 绑定无线局域网 Wi-Fi IP...", id: "wifi", detail: "输入手机 Wi-Fi 地址（如 192.168.9.107）进行纯无线脱机调试" },
      { label: "$(zap) USB 一键挂载 DDI 并激活手机脱机驱动", id: "activate", detail: "首次开机/重启后插线一键激活原生节点引擎" },
      { label: "$(globe) 打开可视化 Web Studio 网页控制台", id: "studio", detail: "在浏览器打开实时投屏、节点拾取与吸管取色面板" },
      { label: "$(info) 查看当前真机连接状态 JSON", id: "status", detail: "读取系统版本、逻辑分辨率、PID 与驱动状态" }
    ], { placeHolder: "选择 iAutoJS 设备操作" });

    if (!pick) return;

    if (pick.id === "auto") {
      const r = await execCliCapture(["connect", "auto"]);
      outputChannel.show(true);
      outputChannel.appendLine(r.stdout || r.stderr);
      refreshDeviceBadge();
    } else if (pick.id === "wifi") {
      const ip = await vscode.window.showInputBox({
        prompt: "请输入手机端显示的局域网 Wi-Fi IP（如 192.168.9.107）",
        placeHolder: "192.168.9.107"
      });
      if (ip) {
        const r = await execCliCapture(["connect", ip.trim()]);
        outputChannel.show(true);
        outputChannel.appendLine(r.stdout || r.stderr);
        refreshDeviceBadge();
      }
    } else if (pick.id === "activate") {
      outputChannel.show(true);
      outputChannel.appendLine("\n[USB Activator] 开始执行一键激活...");
      spawnCliStreaming(["activate"], () => refreshDeviceBadge());
    } else if (pick.id === "studio") {
      const r = await execCliCapture(["status"]);
      try {
        const st = JSON.parse(r.stdout);
        const url = (st.wifiIP && st.wifiIP !== "127.0.0.1") ? `http://${st.wifiIP}:${st.httpPort || 8900}` : "http://127.0.0.1:18900";
        vscode.env.openExternal(vscode.Uri.parse(url));
      } catch (_) {
        vscode.window.showWarningMessage("请先连接手机或运行 iAutoJS-Activator.exe 选择 [2] 打开 USB Web Studio。");
      }
    } else if (pick.id === "status") {
      const r = await execCliCapture(["status"]);
      outputChannel.show(true);
      outputChannel.appendLine(r.stdout || r.stderr);
    }
  });

  context.subscriptions.push(
    outputChannel, statusItemDevice, statusItemRun, statusItemStop, statusItemSnap,
    cmdRun, cmdStop, cmdInspect, cmdDeploy, cmdMenu
  );
}

function deactivate() {
  if (runningProcess) {
    try { runningProcess.kill(); } catch (_) {}
  }
}

module.exports = { activate, deactivate };
