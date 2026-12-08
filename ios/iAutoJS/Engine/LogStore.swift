//
//  LogStore.swift
//  iAutoJS 线程安全日志中心（同时服务 SwiftUI 界面与本地 HTTP 调试台）
//

import Combine
import Foundation

/// 单条结构化日志
struct LogEntry: Identifiable, Codable {
    let id: String
    let timestamp: String
    let level: String
    let message: String

    var formattedLine: String {
        "[\(timestamp)] [\(level)] \(message)"
    }
}

/// 线程安全日志仓库
final class LogStore: ObservableObject {
    static let shared = LogStore()

    @Published private(set) var entries: [LogEntry] = []

    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private let maxEntries = 300
    private let formatter: DateFormatter

    private init() {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        self.formatter = fmt
    }

    func log(_ message: String, level: String = "INFO") {
        let ts: String
        lock.lock()
        ts = formatter.string(from: Date())
        let entry = LogEntry(
            id: UUID().uuidString,
            timestamp: ts,
            level: level,
            message: message
        )
        buffer.append(entry)
        if buffer.count > maxEntries {
            buffer.removeFirst(buffer.count - maxEntries)
        }
        let snapshot = buffer
        lock.unlock()

        DispatchQueue.main.async {
            self.entries = snapshot
        }
    }

    func info(_ message: String) { log(message, level: "INFO") }
    func warn(_ message: String) { log(message, level: "WARN") }
    func error(_ message: String) { log(message, level: "ERROR") }
    func js(_ message: String) { log(message, level: "JS") }

    func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        DispatchQueue.main.async {
            self.entries = []
        }
    }

    func snapshot(limit: Int = 200) -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        if buffer.count <= limit {
            return buffer
        }
        return Array(buffer.suffix(limit))
    }

    func exportPlainText() -> String {
        snapshot(limit: maxEntries)
            .map { $0.formattedLine }
            .joined(separator: "\n")
    }
}
