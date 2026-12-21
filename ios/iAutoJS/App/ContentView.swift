//
//  ContentView.swift
//  iAutoJS v0.7.0 手机端四标签工作台
//  （按编号下载加密脚本包 + ui.json 原生动态参数界面 [禁止手机查看/编辑源码] + 冷启动自动自激活 + 底部安卓风悬浮 Toast，100% 兼容 iOS 15.0+）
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
        ZStack(alignment: .bottom) {
            TabView {
                PackageCenterTabView(
                    controller: controller,
                    packageStore: controller.packageStore,
                    pairing: controller.pairingController,
                    jsRuntime: jsRuntime,
                    keepAlive: controller.keepAliveManager,
                    health: controller.healthMonitor,
                    cloud: controller.cloudAgent
                )
                .tabItem {
                    Label("脚本中心", systemImage: "shippingbox.fill")
                }

                ActivationTabView(
                    controller: controller,
                    pairing: controller.pairingController
                )
                .tabItem {
                    Label("自动激活", systemImage: "bolt.shield.fill")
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
                    cloud: controller.cloudAgent,
                    logStore: logStore
                )
                .tabItem {
                    Label("云控与日志", systemImage: "terminal.fill")
                }
            }

            // 画中画隐形宿主层（严格匹配 440x160=11:4 比例并位于可见视图树顶层，避免 1x1 或被 TabView 遮挡导致系统拒绝启动 PiP）
            PiPLayerHostRepresentable(manager: controller.keepAliveManager)
                .frame(width: 44, height: 16)
                .opacity(0.02)
                .allowsHitTesting(false)

            // 应用内底部安卓风半透明 Toast 弹窗胶囊（跨 App 后台运行时自动切换为 iOS 顶部通知横幅）
            if let toastText = controller.inAppToastText, !toastText.isEmpty {
                Text(toastText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.84))
                    .clipShape(Capsule())
                    .shadow(color: Color.black.opacity(0.25), radius: 6, x: 0, y: 3)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 64)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.inAppToastText)
    }
}

// MARK: - Tab 1: 加密脚本包中心（输编号下载 / 动态参数界面启动 / 苹果 7 双重保活 / 零源码暴露）

private struct PackageCenterTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var packageStore: PackageStore
    @ObservedObject var pairing: SelfPairingController
    @ObservedObject var jsRuntime: JSRuntime
    @ObservedObject var keepAlive: KeepAlivePiPManager
    @ObservedObject var health: MemoryAndDeviceMonitor
    @ObservedObject var cloud: CloudAgent

    @State private var codeInput: String = ""

    var body: some View {
        NavigationView {
            List {
                // 1. 驱动自激活状态、内存水位与防杀后台
                Section(header: Text("驱动自激活、内存健康与苹果 7 防杀后台")) {
                    HStack {
                        Circle()
                            .fill(jsRuntime.driver.isActive ? Color.green : Color.orange)
                            .frame(width: 10, height: 10)
                        Text(driverStatusSummary)
                            .font(.subheadline)
                        Spacer()
                        if !jsRuntime.driver.isActive && pairing.hasAnyPairingCredential {
                            Button("重试自激活") {
                                pairing.startOnDeviceSelfActivation(silentAuto: false)
                            }
                            .font(.caption.bold())
                            .buttonStyle(BorderlessButtonStyle())
                        }
                    }

                    HStack {
                        Text("\(DeviceMetricsCache.shared.snapshot.humanModelName) · 内存 \(String(format: "%.1f", health.footprintMB))MB")
                            .font(.system(.caption, design: .monospaced))
                        if health.batteryPercent >= 0 {
                            Text("· \(health.batteryPercent)%\(health.isCharging ? "⚡" : "")")
                                .font(.system(.caption, design: .monospaced))
                        }
                        Spacer()
                        Button("释放内存") {
                            DispatchQueue.global(qos: .utility).async {
                                health.performMemoryRelief(reason: "界面手动释放")
                            }
                        }
                        .font(.caption.bold())
                        .buttonStyle(BorderlessButtonStyle())
                    }
                    .foregroundColor(.secondary)

                    Toggle("无声混音后台保活（2.5s 断流自动复活）", isOn: Binding(
                        get: { keepAlive.isBackgroundAudioActive },
                        set: { keepAlive.setBackgroundAudioEnabled($0) }
                    ))

                    Toggle("苹果 7 基站双保险保活（防直播/抢麦杀后台）", isOn: Binding(
                        get: { keepAlive.isLocationKeepAliveActive },
                        set: { keepAlive.setLocationKeepAliveEnabled($0) }
                    ))

                    Toggle("前台与待机默认永不息屏", isOn: Binding(
                        get: { health.isKeepScreenOnEnabled },
                        set: { health.setKeepScreenOn($0) }
                    ))

                    Toggle("挂机降亮度省电防烫模式", isOn: Binding(
                        get: { health.isPowerSaveEnabled },
                        set: { health.setPowerSaveMode($0) }
                    ))

                    Toggle("双击物理音量键毫秒急停（防跨App抢屏）", isOn: Binding(
                        get: { keepAlive.volumeEmergencyStopEnabled },
                        set: { keepAlive.volumeEmergencyStopEnabled = $0 }
                    ))

                    if keepAlive.isPiPSupported {
                        Toggle("默认开启悬浮窗并贴右中自动缩小", isOn: Binding(
                            get: { keepAlive.autoStartPiPOnBackground && keepAlive.autoStashPiPToRightMiddle },
                            set: { enabled in
                                keepAlive.autoStartPiPOnBackground = enabled
                                keepAlive.autoStashPiPToRightMiddle = enabled
                            }
                        ))

                        Button(action: { keepAlive.togglePiP() }) {
                            HStack {
                                Image(systemName: keepAlive.isPiPActive ? "pip.exit" : "pip.enter")
                                Text(keepAlive.isPiPActive ? "收起画中画实时日志浮窗" : "开启画中画悬浮状态窗")
                                    .fontWeight(.semibold)
                            }
                        }
                    }

                    if cloud.isWaitingForHuman {
                        Button(action: { cloud.resumeHumanIntervention(approved: true) }) {
                            HStack {
                                Image(systemName: "hand.tap.fill")
                                Text("已完成人工验证 (\(cloud.humanWaitReason)) · 点击继续脚本")
                                    .fontWeight(.bold)
                            }
                            .foregroundColor(.orange)
                        }
                    }

                    if jsRuntime.isRunning || controller.isLoopingEnabled {
                        Button(action: { controller.stopAllExecution() }) {
                            HStack {
                                Image(systemName: "stop.circle.fill")
                                Text("紧急停止运行 (\(jsRuntime.activeScriptName.isEmpty ? "定时循环中" : jsRuntime.activeScriptName))")
                                    .fontWeight(.bold)
                            }
                            .foregroundColor(.red)
                        }
                    }
                }

                // 2. 输入服务器编号下载打包脚本
                Section(
                    header: Text("📥 输入脚本编号下载 / 更新"),
                    footer: Text("说明：电脑端打包好的加密脚本文件夹放至服务器后，在此输入编号（如 1001）即可一键下载到本机；开发期也可在电脑 VS Code 直接局域网发送到手机运行。")
                ) {
                    HStack {
                        Image(systemName: "server.rack")
                            .foregroundColor(.secondary)
                        TextField("脚本服务器地址 (如 http://192.168.1.100:9100)", text: $packageStore.packageServerBaseURL)
                            .font(.system(size: 12, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }

                    HStack(spacing: 10) {
                        TextField("输入脚本编号 (如 1001)", text: $codeInput)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        Button(action: {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            let target = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            packageStore.downloadAndInstallPackage(byCode: target.isEmpty ? packageStore.lastInputCode : target)
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: packageStore.isDownloading ? "arrow.triangle.2.circlepath" : "arrow.down.circle.fill")
                                Text(packageStore.isDownloading ? "下载中" : "下载安装")
                                    .fontWeight(.bold)
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(packageStore.isDownloading ? Color.gray : Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                        }
                        .buttonStyle(BorderlessButtonStyle())
                        .disabled(packageStore.isDownloading)
                    }

                    if !packageStore.downloadStatusMessage.isEmpty {
                        Text(packageStore.downloadStatusMessage)
                            .font(.caption)
                            .foregroundColor(packageStore.downloadStatusMessage.hasPrefix("⚠️") ? .red : .secondary)
                    }
                }

                // 3. 已安装加密脚本包列表（点开仅展示 ui.json 参数设置界面，严禁查看或编辑源码）
                Section(header: Text("📦 已安装脚本包 (\(packageStore.packages.count)) · 点击卡片配置参数")) {
                    if packageStore.packages.isEmpty {
                        Text("暂未安装脚本包，请在上方输入脚本编号下载，或在电脑 VS Code 发送工程运行。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(packageStore.packages) { pkg in
                            NavigationLink(
                                destination: DynamicPackageConfigView(
                                    controller: controller,
                                    packageStore: packageStore,
                                    manifest: pkg
                                )
                            ) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Text("#\(pkg.code)")
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Color.blue.opacity(0.14))
                                            .foregroundColor(.blue)
                                            .cornerRadius(5)

                                        Text(pkg.name)
                                            .font(.headline)
                                            .lineLimit(1)

                                        Spacer()

                                        Button(action: {
                                            packageStore.selectedPackageCode = pkg.code
                                            let code = pkg.code
                                            DispatchQueue.global(qos: .userInitiated).async {
                                                let (ok, err) = controller.runInstalledPackage(code: code)
                                                if !ok, let err = err {
                                                    controller.showToast(message: err, banner: false, durationMs: 3200)
                                                }
                                            }
                                        }) {
                                            Text("▶ 启动")
                                                .font(.caption.bold())
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color(red: 0.08, green: 0.50, blue: 0.24))
                                                .foregroundColor(.white)
                                                .cornerRadius(6)
                                        }
                                        .buttonStyle(BorderlessButtonStyle())
                                    }

                                    if !pkg.description.isEmpty {
                                        Text(pkg.description)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }

                                    HStack {
                                        Image(systemName: pkg.isLicenseRequired ? "key.fill" : "lock.shield.fill")
                                            .font(.system(size: 10))
                                            .foregroundColor(pkg.isLicenseRequired ? .orange : .secondary)
                                        Text("\(pkg.isLicenseRequired ? "商业卡密包" : "加密包") v\(pkg.version) · 更新于 \(pkg.updatedAt) · 点击配置参数")
                                            .font(.caption2)
                                    }
                                    .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .onDelete { indexSet in
                            let currentList = packageStore.packages
                            for idx in indexSet where idx < currentList.count {
                                packageStore.deletePackage(code: currentList[idx].code)
                            }
                        }
                    }
                }

                // 4. 每日多时段定时调度、循环挂机与快捷指令 URL 联动
                Section(
                    header: Text("⏱ 每日定时开跑 & 快捷指令唤醒 (选中: \(packageStore.selectedPackageCode.isEmpty ? "默认首个包" : "#" + packageStore.selectedPackageCode))"),
                    footer: Text("高阶免杀后台技巧：可在 iOS 自带『快捷指令 -> 自动化 -> 特定时间 -> 打开 URL』填入上方复制的 iautojs://run?code=编号，即使 App 被杀后台也能到点自动唤醒、自激活并开跑脚本！")
                ) {
                    Toggle("开启每日多时段定时开跑", isOn: Binding(
                        get: { controller.isDailyScheduleEnabled },
                        set: { controller.setDailyScheduleEnabled($0) }
                    ))

                    HStack {
                        Image(systemName: "clock.fill")
                            .foregroundColor(.blue)
                        TextField("每日时刻，逗号分隔 (如 09:00, 14:30, 21:00)", text: $controller.dailyScheduleTimesText)
                            .font(.system(size: 13, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }

                    Button(action: {
                        let targetCode = packageStore.selectedPackageCode.isEmpty
                            ? (packageStore.packages.first?.code ?? "1001")
                            : packageStore.selectedPackageCode
                        let schemeURL = "iautojs://run?code=\(targetCode)"
                        UIPasteboard.general.string = schemeURL
                        controller.showToast(message: "已复制快捷指令 URL: \(schemeURL)", banner: false)
                    }) {
                        HStack {
                            Image(systemName: "link.badge.plus")
                            Text("复制 iOS 快捷指令定时唤醒链接 (iautojs://)")
                                .font(.subheadline)
                        }
                    }

                    Button("每 30 秒自动循环运行选中脚本包") {
                        controller.startLoopingSelectedPackage(intervalSeconds: 30)
                    }
                    Button("每 5 分钟自动循环运行选中脚本包") {
                        controller.startLoopingSelectedPackage(intervalSeconds: 300)
                    }
                }
            }
            .navigationTitle("iAutoJS v\((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.8.1")")
            .onAppear {
                if codeInput.isEmpty {
                    codeInput = packageStore.lastInputCode
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var driverStatusSummary: String {
        if jsRuntime.driver.isActive {
            return "原生节点驱动已激活 (可脱机跨App)"
        }
        if case .activating(let step) = pairing.phase {
            return "自动激活中: \(step)"
        }
        if case .failed(let err) = pairing.phase {
            let shortErr = err.count > 36 ? String(err.prefix(36)) + "..." : err
            return "激活失败: \(shortErr)"
        }
        if pairing.hasAnyPairingCredential {
            return "驱动待激活 (已存本机凭证)"
        }
        return "驱动未激活 (首次请插电脑或6位码配对)"
    }
}

// MARK: - 加密脚本包动态 UI 2.0 参数配置界面 (支持多标签 Tabs / 滑块 / 分段单选 / 多选胶囊 / 密码框 / 商业卡密校验 / 多方案预设)

private struct DynamicPackageConfigView: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject var controller: AppController
    @ObservedObject var packageStore: PackageStore
    let manifest: InstalledPackageManifest

    @State private var schema: PackageUISchema = PackageUISchema(title: "", subtitle: "", tabs: [], items: [])
    @State private var selectedTabIdx: Int = 0
    @State private var boolValues: [String: Bool] = [:]
    @State private var numValues: [String: Double] = [:]
    @State private var textValues: [String: String] = [:]
    @State private var multiValues: [String: Set<String>] = [:]
    @State private var revealedPasswords: Set<String> = []

    @State private var licenseKeyInput: String = ""
    @State private var licenseStatusLine: String = ""
    @State private var isVerifyingLicense: Bool = false

    @State private var presetNames: [String] = []
    @State private var newPresetName: String = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: manifest.isLicenseRequired ? "key.fill" : "lock.fill")
                        .foregroundColor(manifest.isLicenseRequired ? .orange : .blue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("#\(manifest.code) · \(manifest.name) (v\(manifest.version))")
                            .font(.subheadline.bold())
                        Text(schema.subtitle.isEmpty ? "已打包加密脚本 · 源码受保护不可查看与编辑" : schema.subtitle)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            if manifest.isLicenseRequired {
                Section(header: Text("🔑 商业授权卡密 (绑定本机硬件指纹)")) {
                    HStack(spacing: 8) {
                        TextField("请输入脚本授权卡密...", text: $licenseKeyInput)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button(isVerifyingLicense ? "校验中..." : "在线验证") {
                            verifyLicenseTapped()
                        }
                        .font(.caption.bold())
                        .disabled(isVerifyingLicense)
                    }
                    if !licenseStatusLine.isEmpty {
                        Text(licenseStatusLine)
                            .font(.caption)
                            .foregroundColor(licenseStatusLine.hasPrefix("✅") ? .green : .orange)
                    }
                }
            }

            if !schema.tabs.isEmpty {
                Section {
                    Picker("参数分组", selection: $selectedTabIdx) {
                        ForEach(Array(schema.tabs.enumerated()), id: \.offset) { idx, tab in
                            Text(tab.title).tag(idx)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                }
            }

            Section(header: Text(currentSectionTitle)) {
                let activeFields = currentVisibleFields
                if activeFields.isEmpty {
                    Text("该脚本包无需额外配置参数，可直接点击下方启动运行。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(activeFields) { field in
                        renderField(field)
                    }
                }
            }

            if !schema.allFields.isEmpty {
                Section(header: Text("🗂 多套配置方案预设 (如: 美区养号 / 英区带货)")) {
                    HStack(spacing: 8) {
                        TextField("新预设名称 (如: 方案A)", text: $newPresetName)
                            .font(.subheadline)
                        Button("保存为预设") {
                            let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !name.isEmpty else {
                                controller.showToast(message: "请先输入预设方案名称", banner: false)
                                return
                            }
                            let cur = collectFormDictionary()
                            packageStore.saveUserConfig(forCode: manifest.code, values: cur)
                            if packageStore.savePreset(forCode: manifest.code, name: name, values: cur) {
                                newPresetName = ""
                                presetNames = packageStore.listPresetNames(forCode: manifest.code)
                                controller.showToast(message: "✅ 已保存预设方案: \(name)", banner: false)
                            }
                        }
                        .font(.caption.bold())
                    }

                    if !presetNames.isEmpty {
                        ForEach(presetNames, id: \.self) { pName in
                            HStack {
                                Button(action: {
                                    if let loaded = packageStore.loadPreset(forCode: manifest.code, name: pName) {
                                        packageStore.saveUserConfig(forCode: manifest.code, values: loaded)
                                        reloadSchemaAndValues()
                                        controller.showToast(message: "已切换至预设: \(pName)", banner: false)
                                    }
                                }) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "slider.horizontal.3")
                                            .foregroundColor(.blue)
                                        Text("套用方案：\(pName)")
                                            .foregroundColor(.primary)
                                    }
                                }
                                Spacer()
                                Button(action: {
                                    packageStore.deletePreset(forCode: manifest.code, name: pName)
                                    presetNames = packageStore.listPresetNames(forCode: manifest.code)
                                }) {
                                    Image(systemName: "trash")
                                        .foregroundColor(.red)
                                        .font(.caption)
                                }
                                .buttonStyle(BorderlessButtonStyle())
                            }
                        }
                    }

                    Button("↺ 恢复该脚本包默认出厂参数") {
                        packageStore.resetUserConfigToDefault(forCode: manifest.code)
                        reloadSchemaAndValues()
                        controller.showToast(message: "已恢复默认参数", banner: false)
                    }
                    .font(.caption)
                    .foregroundColor(.orange)
                }
            }

            Section {
                Button(action: {
                    saveCurrentForm()
                    if manifest.isLicenseRequired {
                        packageStore.updateLicenseKey(forCode: manifest.code, newKey: licenseKeyInput)
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let (started, err) = controller.runInstalledPackage(code: manifest.code)
                        DispatchQueue.main.async {
                            if started {
                                controller.showToast(message: "已保存配置并启动 #\(manifest.code)", banner: false)
                                presentationMode.wrappedValue.dismiss()
                            } else if let err = err {
                                controller.showToast(message: err, banner: false, durationMs: 3500)
                            }
                        }
                    }
                }) {
                    HStack {
                        Spacer()
                        Image(systemName: "play.fill")
                        Text("保存配置并立即启动")
                            .fontWeight(.bold)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
                .foregroundColor(.blue)

                Button(action: {
                    saveCurrentForm()
                    if manifest.isLicenseRequired {
                        packageStore.updateLicenseKey(forCode: manifest.code, newKey: licenseKeyInput)
                    }
                    controller.showToast(message: "参数已保存", banner: false)
                }) {
                    HStack {
                        Spacer()
                        Text("仅保存参数配置")
                        Spacer()
                    }
                }
                .foregroundColor(.secondary)
            }
        }
        .navigationTitle("#\(manifest.code) 参数配置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("在线更新") {
                    saveCurrentForm()
                    packageStore.downloadAndInstallPackage(byCode: manifest.code) { ok, msg in
                        if ok {
                            reloadSchemaAndValues()
                        }
                        controller.showToast(message: msg, banner: false)
                    }
                }
            }
        }
        .onAppear {
            reloadSchemaAndValues()
        }
    }

    private var currentVisibleFields: [PackageUIField] {
        if !schema.tabs.isEmpty {
            let safeIdx = min(max(0, selectedTabIdx), schema.tabs.count - 1)
            return schema.tabs[safeIdx].items
        }
        return schema.items
    }

    private var currentSectionTitle: String {
        if !schema.tabs.isEmpty {
            let safeIdx = min(max(0, selectedTabIdx), schema.tabs.count - 1)
            return schema.tabs[safeIdx].title
        }
        return schema.title.isEmpty ? "运行参数设置" : schema.title
    }

    private func verifyLicenseTapped() {
        let key = licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            licenseStatusLine = "⚠️ 请先输入卡密"
            return
        }
        isVerifyingLicense = true
        DispatchQueue.global(qos: .userInitiated).async {
            let res = packageStore.verifyLicenseOnlineOrGrace(
                forCode: manifest.code,
                explicitKey: key,
                licenseServerOverride: manifest.licenseServer ?? ""
            )
            DispatchQueue.main.async {
                self.isVerifyingLicense = false
                switch res {
                case .success(let info):
                    let plan = (info["planName"] as? String) ?? "已授权"
                    let exp = (info["expiresAt"] as? String) ?? ""
                    let hrs = (info["remainingHours"] as? Double) ?? 0
                    self.licenseStatusLine = "✅ \(plan) · 到期: \(exp) (剩余 \(String(format: "%.1f", hrs))h)"
                case .failure(let err):
                    self.licenseStatusLine = err.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func renderField(_ field: PackageUIField) -> some View {
        switch field.type {
        case "section":
            HStack(spacing: 6) {
                Rectangle()
                    .fill(Color.blue)
                    .frame(width: 3, height: 14)
                    .cornerRadius(1.5)
                Text(field.label)
                    .font(.subheadline.bold())
                    .foregroundColor(.primary)
            }
            .padding(.top, 4)

        case "label":
            Text(field.label)
                .font(.caption)
                .foregroundColor(.secondary)

        case "switch":
            Toggle(field.label, isOn: Binding(
                get: { boolValues[field.key] ?? false },
                set: { boolValues[field.key] = $0 }
            ))

        case "segmented":
            VStack(alignment: .leading, spacing: 6) {
                Text(field.label)
                    .font(.subheadline)
                if !field.options.isEmpty {
                    Picker(field.label, selection: Binding(
                        get: {
                            let cur = textValues[field.key] ?? ""
                            return field.options.contains(cur) ? cur : (field.options.first ?? "")
                        },
                        set: { textValues[field.key] = $0 }
                    )) {
                        ForEach(field.options, id: \.self) { opt in
                            Text(opt).tag(opt)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                }
            }
            .padding(.vertical, 2)

        case "select":
            if field.options.isEmpty {
                Text("\(field.label): 无可选项")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                Picker(field.label, selection: Binding(
                    get: {
                        let cur = textValues[field.key] ?? ""
                        return field.options.contains(cur) ? cur : (field.options.first ?? "")
                    },
                    set: { textValues[field.key] = $0 }
                )) {
                    ForEach(field.options, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
            }

        case "multiselect":
            VStack(alignment: .leading, spacing: 8) {
                Text(field.label)
                    .font(.subheadline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                    ForEach(field.options, id: \.self) { opt in
                        let isSelected = (multiValues[field.key] ?? []).contains(opt)
                        Button(action: {
                            var cur = multiValues[field.key] ?? []
                            if cur.contains(opt) { cur.remove(opt) } else { cur.insert(opt) }
                            multiValues[field.key] = cur
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12))
                                Text(opt)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)
                            .background(isSelected ? Color.blue.opacity(0.16) : Color.secondary.opacity(0.10))
                            .foregroundColor(isSelected ? .blue : .primary)
                            .cornerRadius(7)
                        }
                        .buttonStyle(BorderlessButtonStyle())
                    }
                }
            }
            .padding(.vertical, 4)

        case "slider":
            let lo = field.min ?? 0
            let hi = max(lo + 1, field.max ?? 100)
            let st = max(0.01, field.step ?? 1)
            let curVal = min(hi, max(lo, numValues[field.key] ?? lo))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(field.label)
                        .font(.subheadline)
                    Spacer()
                    Text("\(formatNumber(curVal))\(field.unit)")
                        .font(.system(.subheadline, design: .monospaced).bold())
                        .foregroundColor(.blue)
                }
                Slider(
                    value: Binding(
                        get: { min(hi, max(lo, numValues[field.key] ?? lo)) },
                        set: { raw in
                            let stepped = (raw / st).rounded() * st
                            numValues[field.key] = min(hi, max(lo, stepped))
                        }
                    ),
                    in: lo...hi
                )
            }
            .padding(.vertical, 2)

        case "number":
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(field.label)
                    if let lo = field.min, let hi = field.max {
                        Text("范围: \(formatNumber(lo)) ~ \(formatNumber(hi))\(field.unit)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                TextField(field.placeholder.isEmpty ? "0" : field.placeholder, text: Binding(
                    get: { textValues[field.key] ?? "0" },
                    set: { textValues[field.key] = $0 }
                ))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .frame(width: 110)
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }

        case "password":
            VStack(alignment: .leading, spacing: 4) {
                Text(field.label)
                    .font(.subheadline)
                HStack(spacing: 6) {
                    let isShown = revealedPasswords.contains(field.key)
                    if isShown {
                        TextField(field.placeholder.isEmpty ? "请输入密钥/密码..." : field.placeholder, text: Binding(
                            get: { textValues[field.key] ?? "" },
                            set: { textValues[field.key] = $0 }
                        ))
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    } else {
                        SecureField(field.placeholder.isEmpty ? "请输入密钥/密码..." : field.placeholder, text: Binding(
                            get: { textValues[field.key] ?? "" },
                            set: { textValues[field.key] = $0 }
                        ))
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    }
                    Button(action: {
                        if revealedPasswords.contains(field.key) {
                            revealedPasswords.remove(field.key)
                        } else {
                            revealedPasswords.insert(field.key)
                        }
                    }) {
                        Image(systemName: revealedPasswords.contains(field.key) ? "eye.slash" : "eye")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(BorderlessButtonStyle())
                }
            }
            .padding(.vertical, 2)

        case "textarea":
            VStack(alignment: .leading, spacing: 6) {
                Text(field.label)
                    .font(.subheadline)
                TextEditor(text: Binding(
                    get: { textValues[field.key] ?? "" },
                    set: { textValues[field.key] = $0 }
                ))
                .font(.system(size: 13, design: .monospaced))
                .frame(minHeight: 84)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
            }
            .padding(.vertical, 4)

        default:
            VStack(alignment: .leading, spacing: 4) {
                Text(field.label)
                    .font(.subheadline)
                TextField(field.placeholder.isEmpty ? "请输入..." : field.placeholder, text: Binding(
                    get: { textValues[field.key] ?? "" },
                    set: { textValues[field.key] = $0 }
                ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .autocapitalization(.none)
                .disableAutocorrection(true)
            }
            .padding(.vertical, 2)
        }
    }

    private func reloadSchemaAndValues() {
        let loadedSchema = packageStore.loadUISchema(forCode: manifest.code)
        let merged = packageStore.loadMergedUserConfig(forCode: manifest.code)
        var nextBools: [String: Bool] = [:]
        var nextNums: [String: Double] = [:]
        var nextTexts: [String: String] = [:]
        var nextMultis: [String: Set<String>] = [:]

        for item in loadedSchema.allFields where !item.isDisplayOnly && !item.key.isEmpty {
            let raw = merged[item.key]
            switch item.type {
            case "switch":
                if let b = raw as? Bool {
                    nextBools[item.key] = b
                } else if let n = raw as? NSNumber {
                    nextBools[item.key] = n.boolValue
                } else {
                    nextBools[item.key] = false
                }
            case "slider":
                if let n = raw as? NSNumber {
                    nextNums[item.key] = n.doubleValue
                } else if let s = raw as? String, let d = Double(s) {
                    nextNums[item.key] = d
                } else {
                    nextNums[item.key] = item.min ?? 0
                }
            case "number":
                if let n = raw as? NSNumber {
                    nextTexts[item.key] = formatNumber(n.doubleValue)
                } else if let s = raw as? String {
                    nextTexts[item.key] = s
                } else {
                    nextTexts[item.key] = "0"
                }
            case "multiselect":
                if let arr = raw as? [Any] {
                    nextMultis[item.key] = Set(arr.map { String(describing: $0) })
                } else {
                    nextMultis[item.key] = []
                }
            default:
                nextTexts[item.key] = (raw != nil) ? String(describing: raw!) : ""
            }
        }

        self.schema = loadedSchema
        if self.selectedTabIdx >= max(1, loadedSchema.tabs.count) {
            self.selectedTabIdx = 0
        }
        self.boolValues = nextBools
        self.numValues = nextNums
        self.textValues = nextTexts
        self.multiValues = nextMultis
        self.presetNames = packageStore.listPresetNames(forCode: manifest.code)

        if manifest.isLicenseRequired {
            let st = packageStore.loadSavedLicenseState(forCode: manifest.code)
            self.licenseKeyInput = (st["licenseKey"] as? String) ?? ""
            if let exp = st["expiresAt"] as? String, !exp.isEmpty,
               let plan = st["planName"] as? String {
                self.licenseStatusLine = "✅ 已存票据: \(plan) · 到期 \(exp)"
            }
        }
    }

    private func collectFormDictionary() -> [String: Any] {
        var out: [String: Any] = [:]
        for item in schema.allFields where !item.isDisplayOnly && !item.key.isEmpty {
            switch item.type {
            case "switch":
                out[item.key] = boolValues[item.key] ?? false
            case "slider":
                var num = numValues[item.key] ?? (item.min ?? 0.0)
                if let lo = item.min { num = max(lo, num) }
                if let hi = item.max { num = min(hi, num) }
                if num.rounded() == num && num >= Double(Int32.min) && num <= Double(Int32.max) {
                    out[item.key] = Int(num)
                } else {
                    out[item.key] = round(num * 1000.0) / 1000.0
                }
            case "number":
                let rawStr = (textValues[item.key] ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)
                var num = Double(rawStr) ?? 0.0
                if !num.isFinite { num = 0.0 }
                if let lo = item.min { num = max(lo, num) }
                if let hi = item.max { num = min(hi, num) }
                if num.rounded() == num && !rawStr.contains(".") && num >= Double(Int32.min) && num <= Double(Int32.max) {
                    out[item.key] = Int(num)
                } else {
                    out[item.key] = num
                }
            case "multiselect":
                let picked = multiValues[item.key] ?? []
                // 保持与 options 声明一致的稳定顺序
                if !item.options.isEmpty {
                    out[item.key] = item.options.filter { picked.contains($0) }
                } else {
                    out[item.key] = Array(picked).sorted()
                }
            default:
                out[item.key] = textValues[item.key] ?? ""
            }
        }
        return out
    }

    private func saveCurrentForm() {
        packageStore.saveUserConfig(forCode: manifest.code, values: collectFormDictionary())
    }

    private func formatNumber(_ d: Double) -> String {
        guard d.isFinite else { return "0" }
        if d.rounded() == d && d >= Double(Int32.min) && d <= Double(Int32.max) {
            return String(Int(d))
        }
        return String(format: "%.2f", d).replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
    }
}

// MARK: - Tab 2: 冷启动自动自激活 & 免电脑 6 位码无线配对

private struct ActivationTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var pairing: SelfPairingController
    @State private var loopbackAuthorized: Bool = false
    @State private var isPreauthorizingLoopback: Bool = false

    var body: some View {
        NavigationView {
            List {
                Section(
                    header: Text("当前驱动与冷启动三通道自动自激活状态"),
                    footer: Text("iOS 17.4~27 三通道自动自激活机制：\n① 工作室/同Wi-Fi：电脑运行过一次激活器后开启 :9101 无线反射，拔线杀后台重开 App 1秒自动激活（与小火箭完美共存）；\n② 户外 4G/5G 纯单机（免装任何第三方软件）：下方点击一次『预授权 4G/5G 离线自回环』后，户外无电脑杀后台重开 App 自动瞬时开 0.5 秒内置回环自激活并立即释放 VPN 槽位！")
                ) {
                    row("自动化驱动", controller.driverName)
                    row("RemotePairing凭证", pairing.hasRpPairingFile ? "✅ 已保存 (支持重开自动激活)" : "未生成")
                    row("电脑Lockdown凭证", pairing.hasLockdownPairingFile ? "✅ 已保存 (iOS 15~16)" : "未导入")
                    row("内置4G/5G自回环", BuiltinLoopbackTunnel.shared.hasEmbeddedExtensionBundle ? (loopbackAuthorized ? "✅ 已授权就绪 (零弹窗秒激活)" : "待首次点击下方预授权") : "当前签名未嵌入扩展")
                    row("当前阶段", phaseDescription)
                }

                if BuiltinLoopbackTunnel.shared.hasEmbeddedExtensionBundle {
                    Section(
                        header: Text("🚀 户外 4G/5G 纯单机离线自回环 (单包内置 · 免第三方软件)"),
                        footer: Text("只需首次点击授权系统『允许添加 VPN 配置』弹窗一次；激活完成后会自动在 0.1 秒内断开释放，绝不占用小火箭代理。")
                    ) {
                        Button(action: {
                            guard !isPreauthorizingLoopback else { return }
                            isPreauthorizingLoopback = true
                            BuiltinLoopbackTunnel.shared.preauthorizeAndVerify { ok, msg in
                                isPreauthorizingLoopback = false
                                if ok { loopbackAuthorized = true }
                                controller.showToast(message: msg, banner: false, durationMs: 3200)
                            }
                        }) {
                            HStack {
                                Image(systemName: loopbackAuthorized ? "checkmark.shield.fill" : "antenna.radiowaves.left.and.right")
                                Text(isPreauthorizingLoopback ? "正在授权并验证内置 10.7.0.1 回环..." : (loopbackAuthorized ? "重新验证单包 4G/5G 离线自回环" : "一键预授权 4G/5G 离线自回环配置"))
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(isPreauthorizingLoopback)
                    }
                }

                Section(
                    header: Text("局域网无线反射主机 (:9101 免假VPN/与小火箭共存)"),
                    footer: Text("首次插线运行电脑激活器时会自动填入电脑局域网 IP；以后若部署在云服务器或工控机上，也可直接填写服务器 IP。")
                ) {
                    HStack {
                        Text("反射主机 IP")
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("如 192.168.9.100 (激活器自动同步)", text: $pairing.relayHostIP)
                            .font(.system(size: 13, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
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
                    header: Text("方式 A：手机端免电脑无线配对与手动触发激活"),
                    footer: Text("说明：首次在连 Wi-Fi 状态下完成一次 6 位码配对后，以后每次杀后台重开 App 都会自动激活。")
                ) {
                    Button("1. 启动 iOS 17~27 本机 6 位码无线配对") {
                        pairing.startSixDigitPairing()
                    }

                    Button("2. 立即手动触发本机自激活 (Self-Activate)") {
                        pairing.startOnDeviceSelfActivation(silentAuto: false)
                    }
                    .foregroundColor(.blue)

                    TextField("可选：手动指定本机服务 host:port (留空自动发现)", text: $pairing.manualEndpoint)
                        .font(.system(size: 12, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Section(
                    header: Text("方式 B：Windows 一键激活器 (自动写入自激活凭证)"),
                    footer: Text("手机插线连接电脑双击 iAutoJS-Activator.exe 激活一次后，激活器会自动把配对凭证同步进手机，拔线后杀后台重开也能自动自激活！")
                ) {
                    row("当前手机型号", DeviceMetricsCache.shared.snapshot.humanModelName)
                    row("本机 Wi-Fi IP", controller.wifiIP)
                    row("当前进程 PID", "\(SelfRunnerBridge.currentProcessID())")
                }
            }
            .navigationTitle("自动激活管理")
            .onAppear {
                BuiltinLoopbackTunnel.shared.checkAuthorizationStatus { authorized in
                    self.loopbackAuthorized = authorized
                }
            }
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
                Section(header: Text("混合感知、VPN 与存储清理快捷实测")) {
                    Button("1. 抓取当前前台原生无障碍节点树") {
                        DispatchQueue.global(qos: .userInitiated).async {
                            _ = controller.runDumpForegroundNodes()
                        }
                    }
                    Button("2. 执行全屏 Apple Vision 硬件加速 OCR") {
                        controller.runQuickOCRPreview()
                    }
                    Button("3. 检测当前 VPN 状态与前台包名") {
                        DispatchQueue.global(qos: .userInitiated).async {
                            let vpn = SelfRunnerBridge.detectVPNStatus()
                            let fg = SelfRunnerBridge.foregroundApplicationInfo()
                            let active = (vpn["active"] as? Bool) == true
                            let bid = (fg["bundleId"] as? String) ?? ""
                            LogStore.shared.info("VPN已开启=\(active) (\(vpn["interfaces"] ?? [])) | 前台包名=\(bid)")
                            controller.showToast(message: "VPN: \(active ? "已连接" : "未连接") | 包名: \(bid)", banner: false)
                        }
                    }
                    Button("4. 清理脚本历史导入相册缓存 (cleanAlbum)") {
                        DispatchQueue.global(qos: .utility).async {
                            let removed = JSSystemBridge().cleanAlbum()
                            LogStore.shared.info("手动执行 cleanAlbum 完成，共清理 \(removed) 项脚本导入素材")
                            controller.showToast(message: "已清理 \(removed) 项脚本相册缓存", banner: false)
                        }
                    }
                    HStack {
                        TextField("目标 Bundle ID", text: $targetBundleId)
                            .font(.system(size: 13, design: .monospaced))
                            .autocapitalization(.none)
                        Button("跨App启动") {
                            let bid = targetBundleId
                            DispatchQueue.global(qos: .userInitiated).async {
                                _ = SelfRunnerBridge.launchApplication(bundleID: bid)
                            }
                        }
                        .foregroundColor(.blue)
                    }
                }

                Section(header: Text("底层引擎手动探针 (后台异步排障)")) {
                    Button("扫描 DDI 与 usr/lib 路径") {
                        controller.showToast(message: "正在扫描 DDI 路径...", banner: false, durationMs: 1600)
                        DispatchQueue.global(qos: .userInitiated).async { _ = controller.runDDIScan() }
                    }
                    Button("手动执行 dlopen(XCTest) 加载") {
                        controller.showToast(message: "正在加载 XCTest 框架...", banner: false, durationMs: 1600)
                        DispatchQueue.global(qos: .userInitiated).async { _ = controller.runXCTestLoadProbe() }
                    }
                    Button("探测 XCTRunnerDaemonSession 握手") {
                        controller.showToast(message: "正在探测 DaemonSession...", banner: false, durationMs: 1600)
                        DispatchQueue.global(qos: .userInitiated).async { _ = controller.runDaemonSessionProbe() }
                    }
                    Button("显式请求开启系统自动化模式") {
                        controller.showToast(message: "正在请求开启自动化模式...", banner: false, durationMs: 1600)
                        DispatchQueue.global(qos: .userInitiated).async { _ = controller.runEnableAutomationMode() }
                    }
                }

                if !controller.lastReportJSON.isEmpty {
                    Section(header: HStack {
                        Text("最近一次探针输出预览")
                        Spacer()
                        Button("复制") {
                            UIPasteboard.general.string = controller.lastReportJSON
                            controller.showToast(message: "已复制探针报告", banner: false)
                        }
                        .font(.caption)
                    }) {
                        Text(String(controller.lastReportJSON.prefix(1500)))
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            .navigationTitle("节点与视觉")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Tab 4: 自建云控服务器连接、电脑 Web Studio 地址与实时日志控制台

private struct ConsoleTabView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var localServer: LocalServer
    @ObservedObject var cloud: CloudAgent
    @ObservedObject var logStore: LogStore
    @State private var copiedURL = false
    @State private var copiedDiag = false

    private var studioURL: String {
        "http://\(controller.wifiIP):\(localServer.port)"
    }

    private var cloudStateText: String {
        switch cloud.state {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .connected: return "✅ 已在线"
        case .reconnecting(let n): return "重连中 (第\(n)次)"
        }
    }

    var body: some View {
        NavigationView {
            List {
                Section(
                    header: Text("☁️ 自建云控 / 群控中控服务器 (WebSocket)"),
                    footer: Text("设备固定 ID: \(cloud.deviceId)（重签覆盖安装不变）。填入工作室服务器 ws://IP:9100/ws/v1/agent 即可按脚本编号批量下发任务、远程投屏与共享号池。")
                ) {
                    HStack {
                        Text("设备固定 ID").foregroundColor(.secondary)
                        Spacer()
                        Text(cloud.deviceId)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                        Button("复制") {
                            UIPasteboard.general.string = cloud.deviceId
                            controller.showToast(message: "已复制设备 ID", banner: false)
                        }
                        .font(.caption.bold())
                        .buttonStyle(BorderlessButtonStyle())
                    }
                    HStack {
                        Text("连接状态").foregroundColor(.secondary)
                        Spacer()
                        Text(cloudStateText)
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundColor(cloud.state == .connected ? .green : .primary)
                    }

                    TextField("ws://服务器IP:9100/ws/v1/agent", text: $cloud.serverURL)
                        .font(.system(size: 12, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    HStack {
                        TextField("机位编号 (如 A01)", text: $cloud.deviceAlias)
                            .font(.system(size: 12, design: .monospaced))
                        Divider()
                        TextField("分组标签 (如 US,TikTok)", text: $cloud.groupTags)
                            .font(.system(size: 12, design: .monospaced))
                    }

                    SecureField("鉴权 Token (可选)", text: $cloud.token)
                        .font(.system(size: 12, design: .monospaced))

                    Toggle("启动 App 自动连接云控服务器", isOn: $cloud.autoConnect)

                    HStack {
                        Button(cloud.state == .connected ? "重新连接服务器" : "连接云控服务器") {
                            cloud.connect()
                        }
                        .foregroundColor(.blue)
                        Spacer()
                        if cloud.state != .disconnected {
                            Button("断开") {
                                cloud.disconnect()
                            }
                            .foregroundColor(.red)
                        }
                    }
                }

                Section(header: Text("💻 局域网可视化 Web 拾取台 (投屏 + 节点拾取 + 截找图小图)")) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(localServer.isListening ? studioURL : "Web 服务未启动")
                                .font(.system(.headline, design: .monospaced))
                                .foregroundColor(.blue)
                            Text("电脑浏览器或 VS Code 侧边栏打开上方地址即可实时投屏、拾取节点、框选制作找图小图")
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
            .navigationTitle("云控与日志")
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
