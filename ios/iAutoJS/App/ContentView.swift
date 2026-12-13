//
//  ContentView.swift
//  iAutoJS v0.2.0 手机端四标签工作台（脚本库 / 免电脑6位码激活 / 节点与视觉 / 日志控制台，100% 兼容 iOS 15.0+）
//

import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var jsRuntime: JSRuntime
    @ObservedObject var localServer: LocalServer
    @ObservedObject private var logStore = LogStore.shared

    init(controller: AppController, jsRuntime: JSRuntime, localServer: LocalServer) {
        self.controller = controller
        self.jsRuntime = jsRuntime
        self.localServer = localServer
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // 隐藏挂载的 AVSampleBufferDisplayLayer，保障画中画实时日志悬浮窗随时可唤起
            PiPLayerHostRepresentable(manager: controller.keepAliveManager)
                .frame(width: 1, height: 1)

            TabView {
                ScriptsTabView(
                    controller: controller,
                    scriptStore: controller.scriptStore,
                    jsRuntime: jsRuntime,
                    keepAlive: controller.keepAliveManager
                )
                .tabItem {
                    Label("脚本库", systemImage: "play.rectangle.fill")
                }

                ActivationTabView(
                    controller: controller,
                    pairing: controller.pairingController
                )
                .tabItem {
                    Label("免电脑激活", systemImage: "bolt.shield.fill")
                }

                InspectorTabView(
                    controller: controller,
                    jsRuntime: jsRuntime
                )
                .tabItem {
                    Label("节点与视觉", systemImage: "viewfinder")
                }

                ConsoleTabView(
                    controller: controller,
                    localServer: localServer,
                    logStore: logStore
                )
                .tabItem {
                    Label("日志与Web", systemImage: "terminal.fill")
                }
            }
        }
    }
}

// MARK: - Tab 1: 脚本管理、编辑器、后台保活与画中画悬浮窗

private struct ScriptsTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var scriptStore: ScriptStore
    @ObservedObject var jsRuntime: JSRuntime
    @ObservedObject var keepAlive: KeepAlivePiPManager

    @State private var editingScript: ScriptItem?
    @State private var showNewSheet = false
    @State private var newName = ""
    @State private var newCode = "// 新建自动化脚本\npip.setStatus(\"执行中\");\nlog(\"iOS:\", device.systemVersion);\n"

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("运行状态与后台悬浮窗")) {
                    HStack {
                        Circle()
                            .fill(jsRuntime.driver.isActive ? Color.green : Color.orange)
                            .frame(width: 10, height: 10)
                        Text(jsRuntime.driver.isActive ? "原生节点驱动已激活" : "驱动未激活（请前往『免电脑激活』或插线激活）")
                            .font(.subheadline)
                        Spacer()
                    }

                    Toggle("无声混音后台保活（跨 App 不挂起）", isOn: Binding(
                        get: { keepAlive.isBackgroundAudioActive },
                        set: { keepAlive.setBackgroundAudioEnabled($0) }
                    ))

                    if keepAlive.isPiPSupported {
                        Button(action: { keepAlive.togglePiP() }) {
                            HStack {
                                Image(systemName: keepAlive.isPiPActive ? "pip.exit" : "pip.enter")
                                Text(keepAlive.isPiPActive ? "收起画中画实时日志浮窗" : "开启画中画实时日志悬浮窗")
                                    .fontWeight(.semibold)
                            }
                        }
                    }

                    if jsRuntime.isRunning || controller.isLoopingEnabled {
                        Button(action: { controller.stopAllExecution() }) {
                            HStack {
                                Image(systemName: "stop.circle.fill")
                                Text("紧急停止脚本 (\(jsRuntime.activeScriptName.isEmpty ? "循环待命" : jsRuntime.activeScriptName))")
                                    .fontWeight(.bold)
                            }
                            .foregroundColor(.red)
                        }
                    }
                }

                Section(header: HStack {
                    Text("本地脚本列表 (\(scriptStore.scripts.count))")
                    Spacer()
                    Button("+ 新建脚本") {
                        newName = "脚本_\(scriptStore.scripts.count + 1).js"
                        showNewSheet = true
                    }
                    .font(.caption)
                }) {
                    ForEach(scriptStore.scripts) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.name)
                                    .font(.headline)
                                Spacer()
                                Button("编辑") {
                                    editingScript = item
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.15))
                                .cornerRadius(6)

                                Button("▶ 运行") {
                                    scriptStore.selectedScriptId = item.id
                                    _ = controller.runScript(code: item.code, name: item.name)
                                }
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.blue)
                                .foregroundColor(.white)
                                .cornerRadius(6)
                            }
                            Text("更新于 \(item.updatedAt) · \(item.code.count) 字符")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .padding(.vertical, 3)
                    }
                    .onDelete { indexSet in
                        for idx in indexSet where idx < scriptStore.scripts.count {
                            scriptStore.deleteScript(id: scriptStore.scripts[idx].id)
                        }
                    }
                }

                Section(header: Text("定时循环挂机")) {
                    Button("每 30 秒自动循环运行首个选中脚本") {
                        controller.startLoopingSelectedScript(intervalSeconds: 30)
                    }
                    Button("每 5 分钟自动循环运行首个选中脚本") {
                        controller.startLoopingSelectedScript(intervalSeconds: 300)
                    }
                }
            }
            .navigationTitle("iAutoJS v0.2.0")
            .sheet(item: $editingScript) { item in
                ScriptEditorSheet(
                    title: "编辑脚本",
                    initialName: item.name,
                    initialCode: item.code
                ) { savedName, savedCode in
                    scriptStore.upsertScript(id: item.id, name: savedName, code: savedCode)
                }
            }
            .sheet(isPresented: $showNewSheet) {
                ScriptEditorSheet(
                    title: "新建脚本",
                    initialName: newName,
                    initialCode: newCode
                ) { savedName, savedCode in
                    scriptStore.upsertScript(id: nil, name: savedName, code: savedCode)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

private struct ScriptEditorSheet: View {
    @Environment(\.presentationMode) private var presentationMode
    let title: String
    @State var name: String
    @State var code: String
    let onSave: (String, String) -> Void

    init(title: String, initialName: String, initialCode: String, onSave: @escaping (String, String) -> Void) {
        self.title = title
        self._name = State(initialValue: initialName)
        self._code = State(initialValue: initialCode)
        self.onSave = onSave
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                TextField("脚本文件名", text: $name)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .padding(10)
                Divider()
                TextEditor(text: $code)
                    .font(.system(size: 13, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .padding(6)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        onSave(name, code)
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Tab 2: iOS 27 免电脑 6 位码自配对 & 免 VPN 本机自激活

private struct ActivationTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var pairing: SelfPairingController

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("当前驱动与配对凭证状态")) {
                    row("自动化驱动", controller.driverName)
                    row("6位码配对凭证", pairing.hasRpPairingFile ? "✅ 已就绪 (rp_pairing_file)" : "⏳ 未生成")
                    row("Lockdown凭证", pairing.hasLockdownPairingFile ? "✅ 已导入" : "未导入")
                    row("阶段状态", phaseDescription)
                }

                if case .pinCodeReady(let pin) = pairing.phase {
                    Section(header: Text("🔑 系统已连接！请输入以下 6 位配对码")) {
                        VStack(spacing: 8) {
                            Text(pin)
                                .font(.system(size: 38, weight: .heavy, design: .monospaced))
                                .foregroundColor(.blue)
                            Text("请切回『设置 › 开发者』弹窗输入上方 6 位数字（通知横幅也会同步弹出该号码）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                }

                Section(
                    header: Text("方式 A：手机端免电脑无线自激活（无需 VPN 权限）"),
                    footer: Text("说明：首次在连 Wi-Fi 状态下完成一次 6 位码配对后，配对凭证永久保存在本机。后续无需插电脑，直接点击第 2 步即可通过纯软件 CDTunnel 隧道激活原生节点树（若手机刚重启过，首次需挂载 DDI）。")
                ) {
                    Button("1. 启动 iOS 27 本机 6 位码无线配对") {
                        pairing.startSixDigitPairing()
                    }

                    Button("2. 一键免电脑本机自激活 (Self-Activate)") {
                        pairing.startOnDeviceSelfActivation()
                    }
                    .foregroundColor(.blue)

                    TextField("可选：手动指定本机服务 host:port (留空自动发现)", text: $pairing.manualEndpoint)
                        .font(.system(size: 12, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Section(
                    header: Text("方式 B：Windows 一键激活器 (.exe)"),
                    footer: Text("手机插线连接电脑后，双击电脑上的 iAutoJS-Activator.exe 即可全自动挂载 DDI 并完成脱机授权，激活完成后直接拔掉数据线即可脱机运行！")
                ) {
                    row("本机 Wi-Fi IP", controller.wifiIP)
                    row("当前进程 PID", "\(SelfRunnerBridge.currentProcessID())")
                }
            }
            .navigationTitle("免电脑自激活")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("刷新") { controller.refreshDeviceState() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var phaseDescription: String {
        switch pairing.phase {
        case .idle: return "空闲待命"
        case .waitingForSettings: return "等待前往『设置 › 开发者』点击 iAutoJS..."
        case .pinCodeReady(let pin): return "等待输入配对码: \(pin)"
        case .activating(let step): return step
        case .paired(let msg): return "✅ \(msg)"
        case .activated(let msg): return "✅ \(msg)"
        case .failed(let err): return "⚠️ \(err)"
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundColor(.secondary)
            Spacer()
            Text(v)
                .font(.system(.subheadline, design: .monospaced))
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Tab 3: 原生节点树、Vision OCR 与跨 App 快捷实测

private struct InspectorTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var jsRuntime: JSRuntime
    @State private var targetBundleId = "com.apple.Preferences"

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("混合感知引擎快捷实测")) {
                    Button("1. 抓取当前前台原生无障碍节点树") {
                        controller.runDumpForegroundNodes()
                    }
                    Button("2. 执行全屏 Apple Vision 硬件加速 OCR") {
                        controller.runQuickOCRPreview()
                    }
                    HStack {
                        TextField("目标 Bundle ID", text: $targetBundleId)
                            .font(.system(size: 13, design: .monospaced))
                            .autocapitalization(.none)
                        Button("跨App启动") {
                            _ = SelfRunnerBridge.launchApplication(bundleID: targetBundleId)
                        }
                        .foregroundColor(.blue)
                    }
                }

                Section(header: Text("底层引擎手动探针 (调试排障用)")) {
                    Button("扫描 DDI 与 usr/lib 路径") { controller.runDDIScan() }
                    Button("手动执行 dlopen(XCTest) 加载") { controller.runXCTestLoadProbe() }
                    Button("探测 XCTRunnerDaemonSession 握手") { controller.runDaemonSessionProbe() }
                    Button("显式请求开启系统自动化模式") { controller.runEnableAutomationMode() }
                }

                if !controller.lastReportJSON.isEmpty {
                    Section(header: Text("最近一次探针输出预览")) {
                        Text(controller.lastReportJSON.prefix(1500))
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            .navigationTitle("节点与视觉")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Tab 4: 电脑 Web Studio 地址与实时日志控制台

private struct ConsoleTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var localServer: LocalServer
    @ObservedObject var logStore: LogStore
    @State private var copiedURL = false
    @State private var copiedDiag = false

    private var studioURL: String {
        "http://\(controller.wifiIP):\(localServer.port)"
    }

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("💻 电脑端可视化 Web Studio (投屏 + 节点拾取)")) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(localServer.isListening ? studioURL : "Web 服务未启动")
                                .font(.system(.headline, design: .monospaced))
                                .foregroundColor(.blue)
                            Text("电脑浏览器打开上方地址即可实时投屏、鼠标点屏幕高亮原生节点并一键生成脚本代码")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(copiedURL ? "已复制✓" : "复制地址") {
                            UIPasteboard.general.string = studioURL
                            copiedURL = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedURL = false }
                        }
                        .font(.caption.bold())
                    }
                }

                Section(header: HStack {
                    Text("实时运行日志 (\(logStore.entries.count))")
                    Spacer()
                    Button(copiedDiag ? "已复制✓" : "复制诊断报告") {
                        UIPasteboard.general.string = controller.exportFullDiagnosticJSON()
                        copiedDiag = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedDiag = false }
                    }
                    .font(.caption)
                    Button("清空") { logStore.clear() }
                        .font(.caption)
                        .foregroundColor(.red)
                }) {
                    if logStore.entries.isEmpty {
                        Text("暂无日志")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(Array(logStore.entries.reversed())) { entry in
                            Text(entry.formattedLine)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(colorForLevel(entry.level))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .navigationTitle("控制台与日志")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("刷新IP") { controller.refreshDeviceState() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func colorForLevel(_ level: String) -> Color {
        switch level {
        case "ERROR": return .red
        case "WARN": return .orange
        case "JS": return .blue
        default: return .primary
        }
    }
}
