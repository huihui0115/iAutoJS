//
//  ContentView.swift
//  iAutoJS Stage 1 极简诊断与控制界面（100% 兼容 iOS 15.0+）
//

import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var logStore = LogStore.shared
    @ObservedObject var jsRuntime: JSRuntime
    @ObservedObject var localServer: LocalServer
    @State private var copiedHint = false

    private var mapper: CoordinateMapper { CoordinateMapper.current() }

    private var getTaskAllowText: String {
        let parsed = (controller.provisioningInfo["parsed"] as? Bool) ?? false
        if !parsed { return "未解析" }
        return ((controller.provisioningInfo["getTaskAllow"] as? Bool) ?? false) ? "true (开发证)" : "false (分发证)"
    }

    private var netExtText: String {
        let parsed = (controller.provisioningInfo["parsed"] as? Bool) ?? false
        if !parsed { return "未解析" }
        return ((controller.provisioningInfo["hasNetworkExtension"] as? Bool) ?? false) ? "已开启" : "未开启"
    }

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("设备与签名自检")) {
                    infoRow("系统版本", "iOS \(UIDevice.current.systemVersion)")
                    infoRow("当前 PID", "\(SelfRunnerBridge.currentProcessID())")
                    infoRow("逻辑分辨率", "\(Int(mapper.screenWidthPt)) x \(Int(mapper.screenHeightPt)) pt (@\(Int(mapper.scale))x)")
                    infoRow("get-task-allow", getTaskAllowText)
                    infoRow("VPN 扩展权限", netExtText)
                    infoRow("Web 调试台", localServer.isListening ? "http://\(controller.wifiIP):\(localServer.port)" : "未启动")
                }

                Section(header: Text("Stage 1 权限与引擎探针 (v0.1.4)")) {
                    Button("1. 扫描 DDI 与 usr/lib 路径") {
                        controller.runDDIScan()
                    }
                    Button("2. 加载 XCTest & XCUIAutomation") {
                        controller.runXCTestLoadProbe()
                    }
                    Button("3. 探测 XCTRunnerDaemonSession 握手") {
                        controller.runDaemonSessionProbe()
                    }
                    Button("4. 请求开启自动化模式 (enableAutomation)") {
                        controller.runEnableAutomationMode()
                    }
                    Button("5. 抓取当前前台原生节点树") {
                        controller.runDumpForegroundNodes()
                    }
                    if jsRuntime.isRunning {
                        Button("停止当前 JS 脚本") {
                            jsRuntime.stop()
                        }
                        .foregroundColor(.red)
                    } else {
                        Button("6. 运行 JavaScriptCore 节点自检") {
                            controller.runBuiltinJSSelfTest()
                        }
                    }
                }

                Section(header: HStack {
                    Text("运行日志 (\(logStore.entries.count))")
                    Spacer()
                    Button(copiedHint ? "已复制 ✓" : "复制完整报告") {
                        UIPasteboard.general.string = controller.exportFullDiagnosticJSON()
                        copiedHint = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedHint = false
                        }
                    }
                    .font(.caption)
                    Button("清空") {
                        logStore.clear()
                    }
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
            .navigationTitle("iAutoJS POC")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("刷新") {
                        controller.refreshDeviceState()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
                .multilineTextAlignment(.trailing)
        }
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
