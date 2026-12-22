//
//  LogStore.swift
//  iAutoJS 线程安全日志中心（内置 120ms UI 刷新节流、内存紧急瘦身与云控增量游标读取）
//

import Combine
import Foundation

/// 单条结构化日志（带单调递增序号 seq，供云控增量批量拉取）
struct LogEntry: Identifiable, Codable {
    let seq: UInt64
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
    private var nextSeq: UInt64 = 0
    private var publishPending: Bool = false
    private let maxEntries = 300
    private let formatter: DateFormatter

    private init() {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss.SSS"
        self.formatter = fmt
    }

    func log(_ message: String, level: String = "INFO") {
        var shouldScheduleUI = false
        lock.lock()
        nextSeq += 1
        let ts = formatter.string(from: Date())
        let entry = LogEntry(
            seq: nextSeq,
            id: "\(nextSeq)",
            timestamp: ts,
            level: level,
            message: message
        )
        buffer.append(entry)
        if buffer.count > maxEntries {
            buffer.removeFirst(buffer.count - maxEntries)
        }
        if !publishPending {
            publishPending = true
            shouldScheduleUI = true
        }
        lock.unlock()

        // 120ms 节流合并主线程 UI 刷新，防止后台脚本高频打印拖慢 A9/A10 CPU 或造成 SwiftUI 重排抖动
        if shouldScheduleUI {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.flushPublishedEntriesOnMain()
            }
        }
    }

    private func flushPublishedEntriesOnMain() {
        lock.lock()
        let snap = buffer
        publishPending = false
        lock.unlock()
        self.entries = snap
    }

    func info(_ message: String) { log(message, level: "INFO") }
    func warn(_ message: String) { log(message, level: "WARN") }
    func error(_ message: String) { log(message, level: "ERROR") }
    func js(_ message: String) { log(message, level: "JS") }

    func clear() {
        lock.lock()
        buffer.removeAll()
        publishPending = false
        lock.unlock()
        DispatchQueue.main.async {
            self.entries = []
        }
    }

    /// 供苹果 7 内存自愈守护在物理内存逼近警戒线时主动瘦身日志缓存
    func trimTo(limit: Int) {
        let cap = max(30, limit)
        lock.lock()
        if buffer.count > cap {
            buffer.removeFirst(buffer.count - cap)
        }
        let snap = buffer
        lock.unlock()
        DispatchQueue.main.async {
            self.entries = snap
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

    /// 拉取序号大于 afterSeq 的增量日志（供 CloudAgent 批量流式上报中控服务器）
    func entriesAfter(seq afterSeq: UInt64, limit: Int = 100) -> (entries: [LogEntry], latestSeq: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let filtered = buffer.filter { $0.seq > afterSeq }
        let sliced = filtered.count <= limit ? filtered : Array(filtered.suffix(limit))
        let latest = sliced.last?.seq ?? afterSeq
        return (sliced, latest)
    }

    func exportPlainText() -> String {
        snapshot(limit: maxEntries)
            .map { $0.formattedLine }
            .joined(separator: "\n")
    }
}
