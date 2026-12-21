//
//  SystemFSBridge.swift
//  iAutoJS v0.4.0 原生系统增强与安全文件桥接：
//  零死锁剪贴板、系统相册导入 + 历史自动化素材精准清理 (cleanAlbum 防 16G/32G 苹果7爆存储)、RFC6238 2FA TOTP、Base64 二进制模板读写
//

import AVFoundation
import AudioToolbox
import CommonCrypto
import Foundation
import JavaScriptCore
import MediaPlayer
import Network
import Photos
import UIKit

/// 轻量网络状态缓存器（单一 NWPathMonitor 后台监听，毫秒级无阻塞读取 wifi/cellular/wired/none）
private final class NetworkPathCache {
    static let shared = NetworkPathCache()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.iautojs.netpath", qos: .utility)
    private let lock = NSLock()
    private var currentType: String = "unknown"
    private var started = false

    private init() {
        startIfNeeded()
    }

    func startIfNeeded() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            let next: String
            if path.status != .satisfied {
                next = "none"
            } else if path.usesInterfaceType(.wifi) {
                next = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                next = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                next = "wired"
            } else {
                next = "other"
            }
            self?.lock.lock()
            self?.currentType = next
            self?.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    func networkType() -> String {
        startIfNeeded()
        lock.lock()
        let t = currentType
        lock.unlock()
        if t != "unknown" {
            return t
        }
        // 首次启动后最多等待 120ms 给 NWPathMonitor 首回调
        let deadline = ProcessInfo.processInfo.systemUptime + 0.12
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.015)
            lock.lock()
            let cur = currentType
            lock.unlock()
            if cur != "unknown" { return cur }
        }
        return "unknown"
    }
}

/// 隐藏 MPVolumeView 复用器（主线程安全读写系统媒体音量，无界面残留）
private final class SystemVolumeHelper {
    static let shared = SystemVolumeHelper()
    private var volumeView: MPVolumeView?

    private func ensureSliderOnMain() -> UISlider? {
        if volumeView == nil {
            let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
            v.isHidden = false
            v.alpha = 0.01
            volumeView = v
        }
        if let v = volumeView, v.superview == nil {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
            if let win = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first {
                win.addSubview(v)
            }
        }
        return volumeView?.subviews.compactMap { $0 as? UISlider }.first
    }

    func setVolume(_ value: Float) -> Bool {
        let clamped = min(max(value, 0.0), 1.0)
        if Thread.isMainThread {
            guard let slider = ensureSliderOnMain() else { return false }
            slider.value = clamped
            slider.sendActions(for: .valueChanged)
            return true
        }
        var ok = false
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            if let slider = self.ensureSliderOnMain() {
                slider.value = clamped
                slider.sendActions(for: .valueChanged)
                ok = true
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.5)
        return ok
    }
}

/// 轻量音频提示播放器（支持播放沙盒音效或系统提示音，随时可 stopSound 中断）
private final class SoundAlertPlayer {
    static let shared = SoundAlertPlayer()
    private let lock = NSLock()
    private var player: AVAudioPlayer?

    func play(url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        player?.stop()
        player = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, options: [.mixWithOthers])
            try? session.setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            let started = p.play()
            if started {
                player = p
            }
            return started
        } catch {
            LogStore.shared.warn("playSound 播放失败: \(error.localizedDescription)")
            return false
        }
    }

    func stop() {
        lock.lock()
        player?.stop()
        player = nil
        lock.unlock()
    }
}

// MARK: - 1. 原生系统工具桥接 (sys)

@objc protocol JSSystemExport: JSExport {
    func getClipboard() -> String
    func setClipboard(_ text: String) -> Bool
    func vibrate()
    func saveToAlbum(_ source: String) -> Bool
    func saveImageToAlbum(_ source: String) -> Bool
    func saveVideoToAlbum() -> Bool
    func downloadAndSaveToAlbum() -> [String: Any]
    func cleanAlbum() -> Int
    func clearAllPhotos() -> Int
    func modifyFileMD5(_ path: String) -> String
    func totp(_ secret: String) -> String
    func totpRemaining() -> Int
    func getVolume() -> Double
    func setVolume(_ value: Double) -> Bool
    func getNetworkType() -> String
    func isLocked() -> Bool
    func setOrientation(_ mode: String) -> Bool
    func playSound(_ path: String) -> Bool
    func stopSound()
    func pinyin() -> String
}

@objc final class JSSystemBridge: NSObject, JSSystemExport {
    private static let albumTrackerLock = NSLock()
    private static let albumRecordRelPath = ".iauto_album_assets.json"
    var isCancelledCheck: (() -> Bool)?
    var onSuppressVolumeStop: ((Double) -> Void)?

    private static func inferExtension(fromMimeType mime: String?, fallback: String) -> String {
        guard let m = mime?.lowercased() else { return fallback }
        if m.contains("png") { return "png" }
        if m.contains("webp") { return "webp" }
        if m.contains("gif") { return "gif" }
        if m.contains("heic") || m.contains("heif") { return "heic" }
        if m.contains("jpeg") || m.contains("jpg") { return "jpg" }
        if m.contains("quicktime") { return "mov" }
        if m.contains("mp4") || m.contains("mpeg4") { return "mp4" }
        if m.contains("x-m4v") { return "m4v" }
        return fallback
    }

    /// 启动仅针对 iOS SpringBoard 真实系统相册删除确认框的精准点击猎手（严禁误点前台普通 App 按钮）
    private static func startSpringBoardDeleteConfirmHunter() -> (() -> Void) {
        let stopLock = NSLock()
        var active = true
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<50 {
                Thread.sleep(forTimeInterval: 0.32)
                stopLock.lock()
                let alive = active
                stopLock.unlock()
                if !alive { break }

                let snap = SelfRunnerBridge.dumpForegroundNodes(
                    maxDepth: 12,
                    maxNodes: 260,
                    maxChildren: 45,
                    includeSpringBoard: true
                )
                guard let rawNodes = snap["nodes"] as? [[String: Any]] else { continue }
                let sbNodes = rawNodes.filter {
                    (($0["process"] as? String) ?? "") == "SpringBoard" && (($0["visible"] as? Bool) ?? true)
                }
                guard !sbNodes.isEmpty else { continue }
                // 严格确认存在系统弹窗容器且文案属于相册照片/视频删除语境，杜绝误点卸载 App 或其他系统删除确认框
                var dialogUids = Set<String>()
                var byUid: [String: [String: Any]] = [:]
                var hasMediaDeleteContext = false
                for n in sbNodes {
                    let uid = (n["uid"] as? String) ?? ""
                    if !uid.isEmpty { byUid[uid] = n }
                    let nType = (n["type"] as? String) ?? ""
                    if nType == "Alert" || nType == "Sheet" || nType == "ActionSheet" {
                        if !uid.isEmpty { dialogUids.insert(uid) }
                    }
                    let txt = (((n["label"] as? String) ?? "") + " " + ((n["title"] as? String) ?? "")).lowercased()
                    if txt.contains("照片") || txt.contains("相片") || txt.contains("视频") || txt.contains("影片")
                        || txt.contains("项目") || txt.contains("photo") || txt.contains("video")
                        || txt.contains("item") || txt.contains("最近删除") || txt.contains("recently deleted") {
                        hasMediaDeleteContext = true
                    }
                }
                guard !dialogUids.isEmpty && hasMediaDeleteContext else { continue }

                func isInsideDialog(_ node: [String: Any]) -> Bool {
                    var parent = (node["parentUid"] as? String) ?? ""
                    var hops = 0
                    while !parent.isEmpty && hops < 12 {
                        if dialogUids.contains(parent) { return true }
                        parent = (byUid[parent]?["parentUid"] as? String) ?? ""
                        hops += 1
                    }
                    return false
                }

                for item in sbNodes {
                    let nType = (item["type"] as? String) ?? ""
                    guard nType == "Button", isInsideDialog(item) else { continue }

                    let label = ((item["label"] as? String) ?? (item["title"] as? String) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    let lower = label.lowercased()
                    let hasZhDelete = label.contains("删除") || label.contains("刪除")
                    let hasEnDelete = (lower == "delete" || lower.hasPrefix("delete ") || lower.hasPrefix("delete("))
                    let isCancelOrNeg = label.contains("不") || label.contains("取消") ||
                                        lower.contains("don't") || lower.contains("dont") || lower.contains("cancel")
                    if (hasZhDelete || hasEnDelete) && !isCancelOrNeg {
                        let x = ((item["x"] as? Double) ?? 0) + ((item["width"] as? Double) ?? 0) * 0.5
                        let y = ((item["y"] as? Double) ?? 0) + ((item["height"] as? Double) ?? 0) * 0.5
                        if x > 0 && y > 0 {
                            _ = SelfRunnerBridge.synthesizeTap(x: x, y: y, durationMs: 45)
                            break
                        }
                    }
                }
            }
        }
        return {
            stopLock.lock()
            active = false
            stopLock.unlock()
        }
    }

    func getClipboard() -> String {
        if Thread.isMainThread {
            return UIPasteboard.general.string ?? ""
        }
        var result = ""
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            result = UIPasteboard.general.string ?? ""
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
        return result
    }

    func setClipboard(_ text: String) -> Bool {
        if Thread.isMainThread {
            UIPasteboard.general.string = text
            return true
        }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            UIPasteboard.general.string = text
            sem.signal()
        }
        return sem.wait(timeout: .now() + 2.0) == .success
    }

    func vibrate() {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    /// 支持将网络 URL (http/https 视频或图片)、Documents/data 沙盒相对路径、或 data:image Base64 存入系统相册，并记录 assetId 供后续 cleanAlbum 精准清理
    func saveToAlbum(_ source: String) -> Bool {
        saveMediaToAlbumInternal(source: source, forceKind: nil, timeoutSec: 60, allowActivePackageImages: true)
    }

    func saveToAlbumFromExternalAPI(_ source: String) -> Bool {
        saveMediaToAlbumInternal(source: source, forceKind: nil, timeoutSec: 60, allowActivePackageImages: false)
    }

    func saveImageToAlbum(_ source: String) -> Bool {
        saveMediaToAlbumInternal(source: source, forceKind: "image", timeoutSec: 45, allowActivePackageImages: true)
    }

    /// JS 调用: sys.saveVideoToAlbum(source, timeoutSec?)
    func saveVideoToAlbum() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard let first = args.first, let src = first.toString() else { return false }
        let timeoutSec = (args.count >= 2 && !args[1].isUndefined && !args[1].isNull)
            ? max(10, Int(args[1].toInt32()))
            : 90
        return saveMediaToAlbumInternal(source: src, forceKind: "video", timeoutSec: timeoutSec, allowActivePackageImages: true)
    }

    /// 流式下载远程图片/视频 → 可选改 MD5 去重 → 写入系统相册 → 自动清理临时文件一条龙
    /// JS 调用: sys.downloadAndSaveToAlbum(url, opts?)
    func downloadAndSaveToAlbum() -> [String: Any] {
        if isCancelledCheck?() == true {
            return ["ok": false, "error": "cancelled"]
        }
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard let first = args.first, !first.isUndefined, !first.isNull,
              let urlStr = first.toString()?.trimmingCharacters(in: .whitespacesAndNewlines),
              let remoteURL = URL(string: urlStr),
              (urlStr.lowercased().hasPrefix("http://") || urlStr.lowercased().hasPrefix("https://")) else {
            return ["ok": false, "error": "无效的远程媒体 URL"]
        }

        var shouldModifyMD5 = true
        var forceKind: String?
        var timeoutSec = 90
        var customHeaders: [String: String] = [:]
        if args.count >= 2 && args[1].isObject, let optDict = args[1].toDictionary() {
            if let m = optDict["modifyMD5"] as? Bool { shouldModifyMD5 = m }
            if let k = optDict["kind"] as? String {
                let lk = k.lowercased()
                if lk == "video" || lk == "image" { forceKind = lk }
            }
            if let t = (optDict["timeoutSec"] as? NSNumber)?.intValue {
                timeoutSec = max(10, min(600, t))
            } else if let tMs = (optDict["timeoutMs"] as? NSNumber)?.intValue {
                timeoutSec = max(10, min(600, tMs / 1000))
            }
            if let hdrs = optDict["headers"] as? [AnyHashable: Any] {
                for (k, v) in hdrs where !(v is NSNull) {
                    customHeaders[String(describing: k)] = String(describing: v)
                }
            }
        }

        // 1. 确认相册权限
        let authSem = DispatchSemaphore(value: 0)
        var authorized = false
        if #available(iOS 14, *) {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                authorized = (status == .authorized || status == .limited)
                authSem.signal()
            }
        } else {
            PHPhotoLibrary.requestAuthorization { status in
                authorized = (status == .authorized)
                authSem.signal()
            }
        }
        _ = authSem.wait(timeout: .now() + 15.0)
        guard authorized else {
            return ["ok": false, "error": "未获得系统相册权限"]
        }

        // 2. 流式下载至临时目录
        var req = URLRequest(url: remoteURL, timeoutInterval: Double(timeoutSec))
        for (k, v) in customHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let dlSem = DispatchSemaphore(value: 0)
        let dlLock = NSLock()
        var downloadedURL: URL?
        var dlErr: String?
        let defaultExt = (forceKind == "image") ? "jpg" : "mp4"
        let rawUrlExt = remoteURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)

        let task = URLSession.shared.downloadTask(with: req) { tmpURL, resp, err in
            defer { dlSem.signal() }
            if let err = err {
                dlLock.lock(); dlErr = err.localizedDescription; dlLock.unlock()
                return
            }
            if let httpResp = resp as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
                dlLock.lock(); dlErr = "HTTP \(httpResp.statusCode)"; dlLock.unlock()
                return
            }
            guard let tmpURL = tmpURL else {
                dlLock.lock(); dlErr = "下载响应为空"; dlLock.unlock()
                return
            }
            let mime = (resp as? HTTPURLResponse)?.mimeType ?? resp?.mimeType
            let finalExt = rawUrlExt.isEmpty ? Self.inferExtension(fromMimeType: mime, fallback: defaultExt) : rawUrlExt
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("iauto_\(UUID().uuidString).\(finalExt)")
            do {
                try FileManager.default.moveItem(at: tmpURL, to: dest)
                dlLock.lock(); downloadedURL = dest; dlLock.unlock()
            } catch {
                dlLock.lock(); dlErr = error.localizedDescription; dlLock.unlock()
            }
        }
        task.resume()

        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutSec)
        var finished = false
        while ProcessInfo.processInfo.systemUptime < deadline {
            if isCancelledCheck?() == true {
                task.cancel()
                return ["ok": false, "error": "cancelled"]
            }
            if dlSem.wait(timeout: .now() + 0.08) == .success {
                finished = true
                break
            }
        }
        if !finished { task.cancel() }

        dlLock.lock()
        let localFile = downloadedURL
        let finalDlErr = dlErr
        dlLock.unlock()
        guard let fileURL = localFile else {
            return ["ok": false, "error": finalDlErr ?? (finished ? "下载失败" : "下载超时")]
        }
        defer {
            try? FileManager.default.removeItem(at: fileURL)
        }

        // 3. 可选安全改 MD5 去重（MP4/MOV 写标准 16B free atom，其余格式追加 8B 随机盐）
        let extLower = fileURL.pathExtension.lowercased()
        let isVideo = (forceKind != nil) ? (forceKind == "video") : ["mp4", "mov", "m4v"].contains(extLower)
        var newMD5 = ""
        if shouldModifyMD5 {
            do {
                var randomSalt = [UInt8](repeating: 0, count: 8)
                for i in 0..<8 { randomSalt[i] = UInt8.random(in: 0...255) }
                let tailBytes: Data
                if isVideo {
                    var box: [UInt8] = [0x00, 0x00, 0x00, 0x10, 0x66, 0x72, 0x65, 0x65]
                    box.append(contentsOf: randomSalt)
                    tailBytes = Data(box)
                } else {
                    tailBytes = Data(randomSalt)
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                try handle.seekToEnd()
                try handle.write(contentsOf: tailBytes)
                try handle.close()
                newMD5 = (try? JSCryptoBridge.streamingMD5Hex(of: fileURL)) ?? ""
            } catch {
                LogStore.shared.warn("downloadAndSaveToAlbum 修改 MD5 失败，将继续按原文件入相册: \(error.localizedDescription)")
            }
        } else {
            newMD5 = (try? JSCryptoBridge.streamingMD5Hex(of: fileURL)) ?? ""
        }
        let fileBytes = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? NSNumber)?.intValue ?? 0

        // 4. 写入 PHPhotoLibrary 并登记资产 ID 供 cleanAlbum 精准清理
        let saveSem = DispatchSemaphore(value: 0)
        var saveOk = false
        var saveErr: String?
        var createdLocalId: String?
        PHPhotoLibrary.shared().performChanges({
            let req = isVideo
                ? PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                : PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
            createdLocalId = req?.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { ok, err in
            saveOk = ok
            saveErr = err?.localizedDescription
            saveSem.signal()
        })
        _ = saveSem.wait(timeout: .now() + 25.0)
        if saveOk, let assetId = createdLocalId, !assetId.isEmpty {
            Self.recordImportedAssetId(assetId)
        }
        var out: [String: Any] = [
            "ok": saveOk,
            "isVideo": isVideo,
            "bytes": fileBytes,
            "md5": newMD5,
            "md5Modified": shouldModifyMD5
        ]
        if let err = saveErr, !saveOk {
            out["error"] = err
        }
        return out
    }

    private func saveMediaToAlbumInternal(
        source: String,
        forceKind: String?,
        timeoutSec: Int,
        allowActivePackageImages: Bool
    ) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // 1. 确认相册权限
        let authSem = DispatchSemaphore(value: 0)
        var authorized = false
        if #available(iOS 14, *) {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                authorized = (status == .authorized || status == .limited)
                authSem.signal()
            }
        } else {
            PHPhotoLibrary.requestAuthorization { status in
                authorized = (status == .authorized)
                authSem.signal()
            }
        }
        _ = authSem.wait(timeout: .now() + 15.0)
        guard authorized else {
            LogStore.shared.error("写入相册失败：未获得系统相册权限")
            return false
        }

        // 2. 准备本地临时文件或沙盒路径
        var tempCleanupURL: URL?
        defer {
            if let tmp = tempCleanupURL {
                try? FileManager.default.removeItem(at: tmp)
            }
        }

        let targetFileURL: URL
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            if isCancelledCheck?() == true { return false }
            guard let remoteURL = URL(string: trimmed) else { return false }
            let dlSem = DispatchSemaphore(value: 0)
            let dlLock = NSLock()
            var downloadedURL: URL?
            var statusErrMsg: String?
            let defaultExt = (forceKind == "image") ? "jpg" : "mp4"
            let rawUrlExt = remoteURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)

            let task = URLSession.shared.downloadTask(with: remoteURL) { tmpURL, resp, err in
                defer { dlSem.signal() }
                if let err = err {
                    dlLock.lock(); statusErrMsg = err.localizedDescription; dlLock.unlock()
                    return
                }
                if let httpResp = resp as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
                    dlLock.lock(); statusErrMsg = "HTTP \(httpResp.statusCode)"; dlLock.unlock()
                    return
                }
                guard let tmpURL = tmpURL else { return }
                let mime = (resp as? HTTPURLResponse)?.mimeType ?? resp?.mimeType
                let finalExt = rawUrlExt.isEmpty ? Self.inferExtension(fromMimeType: mime, fallback: defaultExt) : rawUrlExt
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("iauto_\(UUID().uuidString).\(finalExt)")
                do {
                    try FileManager.default.moveItem(at: tmpURL, to: dest)
                    dlLock.lock(); downloadedURL = dest; dlLock.unlock()
                } catch {
                    dlLock.lock(); statusErrMsg = error.localizedDescription; dlLock.unlock()
                }
            }
            task.resume()
            let deadline = ProcessInfo.processInfo.systemUptime + Double(max(5, timeoutSec))
            var finished = false
            while ProcessInfo.processInfo.systemUptime < deadline {
                if isCancelledCheck?() == true {
                    task.cancel()
                    return false
                }
                if dlSem.wait(timeout: .now() + 0.08) == .success {
                    finished = true
                    break
                }
            }
            if !finished {
                task.cancel()
            }
            dlLock.lock()
            let safeDownloadedURL = downloadedURL
            let safeStatusErrMsg = statusErrMsg
            dlLock.unlock()
            guard let dl = safeDownloadedURL else {
                let reason = safeStatusErrMsg ?? (finished ? "响应为空" : "下载超时")
                LogStore.shared.error("下载远程媒体入相册失败 (\(reason)): \(trimmed)")
                return false
            }
            tempCleanupURL = dl
            targetFileURL = dl
        } else if trimmed.hasPrefix("base64:") || trimmed.contains(";base64,") {
            let b64Part = trimmed.components(separatedBy: ",").last?.replacingOccurrences(of: "base64:", with: "") ?? ""
            guard let data = Data(base64Encoded: b64Part, options: .ignoreUnknownCharacters) else { return false }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("iauto_\(UUID().uuidString).jpg")
            do {
                try data.write(to: dest)
                tempCleanupURL = dest
                targetFileURL = dest
            } catch {
                return false
            }
        } else {
            // 严格限制目录边界（仅在 JS 脚本运行时允许读取当前包内的媒体，防止外部 HTTP API 越权导出已安装加密包私有模板图）
            var resolvedLocal: URL?
            if allowActivePackageImages, let pkgImgDir = VisionEngine.currentEffectivePackageImagesDirectory {
                let pkgRoot = pkgImgDir.deletingLastPathComponent().standardizedFileURL.path
                let pkgPrefix = pkgRoot.hasSuffix("/") ? pkgRoot : (pkgRoot + "/")
                let imgRoot = pkgImgDir.standardizedFileURL.path
                let imgPrefix = imgRoot.hasSuffix("/") ? imgRoot : (imgRoot + "/")

                let cand1 = pkgImgDir.appendingPathComponent(trimmed).standardizedFileURL
                let cand2 = pkgImgDir.deletingLastPathComponent().appendingPathComponent(trimmed).standardizedFileURL
                if cand1.path.hasPrefix(imgPrefix) && FileManager.default.fileExists(atPath: cand1.path) {
                    resolvedLocal = cand1
                } else if cand2.path.hasPrefix(pkgPrefix) &&
                          !cand2.lastPathComponent.hasSuffix(".iaenc") &&
                          FileManager.default.fileExists(atPath: cand2.path) {
                    resolvedLocal = cand2
                }
            }
            if resolvedLocal == nil, let dataURL = JSFileSystemBridge.resolveSafeDataURL(trimmed),
               FileManager.default.fileExists(atPath: dataURL.path) {
                resolvedLocal = dataURL
            }
            guard let localURL = resolvedLocal else {
                LogStore.shared.error("存入相册未找到本地文件: \(trimmed)")
                return false
            }
            targetFileURL = localURL
        }

        // 3. 写入 PHPhotoLibrary 并记录 localIdentifier
        let extLower = targetFileURL.pathExtension.lowercased()
        let isVideo: Bool
        if let fk = forceKind {
            isVideo = (fk == "video")
        } else {
            isVideo = ["mp4", "mov", "m4v"].contains(extLower)
        }
        let saveSem = DispatchSemaphore(value: 0)
        var saveOk = false
        var createdLocalId: String?

        PHPhotoLibrary.shared().performChanges({
            let req = isVideo
                ? PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: targetFileURL)
                : PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: targetFileURL)
            createdLocalId = req?.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { ok, err in
            saveOk = ok
            if let err = err {
                LogStore.shared.error("写入系统相册失败: \(err.localizedDescription)")
            }
            saveSem.signal()
        })
        _ = saveSem.wait(timeout: .now() + 25.0)
        if saveOk, let assetId = createdLocalId, !assetId.isEmpty {
            Self.recordImportedAssetId(assetId)
        }
        return saveOk
    }

    /// 精准清理通过 saveToAlbum 导入的历史自动化素材与陈旧临时缓存（保护 16GB/32GB iPhone 7 不爆存储，绝不触碰非脚本相册照片）
    /// JS 调用: sys.cleanAlbum(keepLastN?) -> 返回清理的相册条目数
    func cleanAlbum() -> Int {
        if isCancelledCheck?() == true { return 0 }
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        let keepLast = (args.first != nil && !args[0].isUndefined && !args[0].isNull)
            ? max(0, Int(args[0].toInt32()))
            : 0
        return cleanAlbum(keepLastCount: keepLast)
    }

    func cleanAlbum(keepLastCount: Int) -> Int {
        let keepLast = max(0, keepLastCount)

        // 仅清理 tmp 目录下超过 10 分钟的陈旧 iauto_* 临时媒体文件，避免误删并发线程正在下载中的文件
        let tmpDir = FileManager.default.temporaryDirectory
        let now = Date()
        if let tmpItems = try? FileManager.default.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            for item in tmpItems where item.lastPathComponent.hasPrefix("iauto_") {
                let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if now.timeIntervalSince(mtime) > 600.0 {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }

        let allIds = Self.loadRecordedAssetIds()
        guard allIds.count > keepLast else { return 0 }

        let toDeleteIds = Array(allIds.prefix(allIds.count - keepLast))
        let remainingIds = keepLast > 0 ? Array(allIds.suffix(keepLast)) : []

        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: toDeleteIds, options: nil)
        guard fetchResult.count > 0 else {
            Self.saveRecordedAssetIds(remainingIds)
            return 0
        }

        // 启动 SpringBoard 确认弹窗自动点击猎手，解决 iOS 删除相册资产弹出系统确认框卡住 30s 的问题
        let stopHunter = Self.startSpringBoardDeleteConfirmHunter()
        defer { stopHunter() }

        let delSem = DispatchSemaphore(value: 0)
        var delOk = false
        let countToRemove = fetchResult.count
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(fetchResult as NSFastEnumeration)
        }, completionHandler: { ok, err in
            delOk = ok
            if let err = err {
                LogStore.shared.warn("cleanAlbum 删除相册资产未完成: \(err.localizedDescription)")
            }
            delSem.signal()
        })
        _ = delSem.wait(timeout: .now() + 30.0)
        if delOk {
            Self.saveRecordedAssetIds(remainingIds)
            LogStore.shared.info("已清理 \(countToRemove) 个历史自动化相册素材（剩余保留 \(remainingIds.count) 个）")
            return countToRemove
        }
        return 0
    }

    /// 删除系统相册中的【全部照片与视频】，并在后台联动原生节点自动点击 iOS SpringBoard 弹出的『删除 / Delete』确认框！
    func clearAllPhotos() -> Int {
        if isCancelledCheck?() == true { return 0 }
        let authSem = DispatchSemaphore(value: 0)
        var authorized = false
        if #available(iOS 14, *) {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                authorized = (status == .authorized || status == .limited)
                authSem.signal()
            }
        } else {
            PHPhotoLibrary.requestAuthorization { status in
                authorized = (status == .authorized)
                authSem.signal()
            }
        }
        _ = authSem.wait(timeout: .now() + 15.0)
        guard authorized else {
            LogStore.shared.error("clearAllPhotos 失败：未获得系统相册读写权限")
            return 0
        }

        let allAssets = PHAsset.fetchAssets(with: nil)
        let totalCount = allAssets.count
        guard totalCount > 0 else { return 0 }

        let stopHunter = Self.startSpringBoardDeleteConfirmHunter()
        defer { stopHunter() }

        let delSem = DispatchSemaphore(value: 0)
        var delOk = false
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(allAssets as NSFastEnumeration)
        }, completionHandler: { ok, err in
            delOk = ok
            if let err = err {
                LogStore.shared.warn("clearAllPhotos 未完成: \(err.localizedDescription)")
            }
            delSem.signal()
        })
        _ = delSem.wait(timeout: .now() + 25.0)

        if delOk {
            Self.saveRecordedAssetIds([])
            LogStore.shared.info("已清空系统相册全部内容，共删除 \(totalCount) 项媒体文件")
            return totalCount
        }
        return 0
    }

    /// 向媒体文件尾部安全追加去重数据（MP4/MOV 写入合法 16 字节 ISO BMFF `free` Box，其余格式追加 8 字节随机盐）并流式计算新 MD5
    func modifyFileMD5(_ path: String) -> String {
        if isCancelledCheck?() == true { return "" }
        guard let url = JSFileSystemBridge.resolveSafeDataURL(path),
              url != JSFileSystemBridge.dataRootURL else {
            LogStore.shared.warn("modifyFileMD5 路径无效: \(path)")
            return ""
        }
        return JSFileSystemBridge.withFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else {
                LogStore.shared.warn("modifyFileMD5 未找到文件: \(path)")
                return ""
            }
            do {
                var randomSalt = [UInt8](repeating: 0, count: 8)
                for i in 0..<8 { randomSalt[i] = UInt8.random(in: 0...255) }

                let ext = url.pathExtension.lowercased()
                let tailBytes: Data
                if ["mp4", "mov", "m4v"].contains(ext) {
                    // 标准 16 字节 MP4/QuickTime free Atom Box: [size=16 (Big-Endian)] + ['f','r','e','e'] + [8B salt]
                    var box: [UInt8] = [0x00, 0x00, 0x00, 0x10, 0x66, 0x72, 0x65, 0x65]
                    box.append(contentsOf: randomSalt)
                    tailBytes = Data(box)
                } else {
                    tailBytes = Data(randomSalt)
                }

                let writeHandle = try FileHandle(forWritingTo: url)
                try writeHandle.seekToEnd()
                try writeHandle.write(contentsOf: tailBytes)
                try writeHandle.close()

                return try JSCryptoBridge.streamingMD5Hex(of: url)
            } catch {
                LogStore.shared.error("modifyFileMD5 失败: \(error.localizedDescription)")
                return ""
            }
        }
    }

    private static func recordImportedAssetId(_ id: String) {
        albumTrackerLock.lock()
        defer { albumTrackerLock.unlock() }
        var list = loadRecordedAssetIdsUnlocked()
        if !list.contains(id) {
            list.append(id)
        }
        saveRecordedAssetIdsUnlocked(list)
    }

    private static func loadRecordedAssetIds() -> [String] {
        albumTrackerLock.lock()
        defer { albumTrackerLock.unlock() }
        return loadRecordedAssetIdsUnlocked()
    }

    private static func saveRecordedAssetIds(_ ids: [String]) {
        albumTrackerLock.lock()
        defer { albumTrackerLock.unlock() }
        saveRecordedAssetIdsUnlocked(ids)
    }

    private static func loadRecordedAssetIdsUnlocked() -> [String] {
        guard let url = JSFileSystemBridge.resolveSafeDataURL(albumRecordRelPath),
              let data = try? Data(contentsOf: url),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return arr
    }

    private static func saveRecordedAssetIdsUnlocked(_ ids: [String]) {
        guard let url = JSFileSystemBridge.resolveSafeDataURL(albumRecordRelPath),
              let data = try? JSONEncoder().encode(ids) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 计算标准 RFC 6238 6位谷歌身份验证器动态码 (2FA TOTP, SHA1, 30s)
    func totp(_ secret: String) -> String {
        guard let keyData = Self.base32Decode(secret), !keyData.isEmpty else {
            LogStore.shared.warn("totp 密钥无效 (需为 Base32 格式)")
            return ""
        }
        let counter = UInt64(Date().timeIntervalSince1970) / 30
        var bigEndianCounter = counter.bigEndian
        let counterData = withUnsafeBytes(of: &bigEndianCounter) { Data($0) }

        var hmac = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        keyData.withUnsafeBytes { keyPtr in
            counterData.withUnsafeBytes { cntPtr in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA1),
                    keyPtr.baseAddress,
                    keyData.count,
                    cntPtr.baseAddress,
                    counterData.count,
                    &hmac
                )
            }
        }

        let offset = Int(hmac[hmac.count - 1] & 0x0f)
        let truncated = (UInt32(hmac[offset] & 0x7f) << 24)
            | (UInt32(hmac[offset + 1]) << 16)
            | (UInt32(hmac[offset + 2]) << 8)
            | UInt32(hmac[offset + 3])
        let code = truncated % 1_000_000
        return String(format: "%06u", code)
    }

    /// 当前 30 秒 TOTP 周期剩余有效秒数 (1 ~ 30)
    func totpRemaining() -> Int {
        let now = Int(Date().timeIntervalSince1970)
        return 30 - (now % 30)
    }

    /// 读取当前系统媒体输出音量 (0.0 ~ 1.0)
    func getVolume() -> Double {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true)
        let vol = Double(session.outputVolume)
        return (vol * 1000.0).rounded() / 1000.0
    }

    /// 精确设置系统媒体音量 (0.0 ~ 1.0)，自动抑制音量键急停误触
    func setVolume(_ value: Double) -> Bool {
        if isCancelledCheck?() == true { return false }
        let clamped = min(max(value.isFinite ? value : 0.0, 0.0), 1.0)
        onSuppressVolumeStop?(1.8)
        return SystemVolumeHelper.shared.setVolume(Float(clamped))
    }

    /// 读取当前网络连接类型 ("wifi" | "cellular" | "wired" | "other" | "none")
    func getNetworkType() -> String {
        NetworkPathCache.shared.networkType()
    }

    /// 检测屏幕当前是否处于锁屏状态
    func isLocked() -> Bool {
        SelfRunnerBridge.isDeviceScreenLocked()
    }

    /// 主动设置前台屏幕方向 ("portrait" | "portraitUpsideDown" | "landscape" | "landscapeLeft" | "landscapeRight" 或数字 1~4)
    func setOrientation(_ mode: String) -> Bool {
        if isCancelledCheck?() == true { return false }
        let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let code: Int
        switch clean {
        case "1", "portrait", "vertical", "v":
            code = 1
        case "2", "portraitupsidedown", "upsidedown":
            code = 2
        case "3", "landscape", "landscapeleft", "left", "h", "horizontal":
            code = 3
        case "4", "landscaperight", "right":
            code = 4
        default:
            if let num = Int(clean), (1...4).contains(num) {
                code = num
            } else {
                LogStore.shared.warn("setOrientation 不支持的方向参数: \(mode)")
                return false
            }
        }
        return SelfRunnerBridge.setDeviceOrientation(code)
    }

    /// 播放提示音（支持 "beep" / "alert" / "system:<id>" 或 Documents/data 下的 mp3/wav/m4a/caf 文件）
    func playSound(_ path: String) -> Bool {
        if isCancelledCheck?() == true { return false }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty || lower == "beep" || lower == "default" {
            AudioServicesPlaySystemSound(1057)
            return true
        }
        if lower == "alert" || lower == "alarm" {
            AudioServicesPlaySystemSound(1005)
            return true
        }
        if lower.hasPrefix("system:"), let sid = UInt32(trimmed.dropFirst(7)) {
            AudioServicesPlaySystemSound(SystemSoundID(sid))
            return true
        }
        guard let url = JSFileSystemBridge.resolveSafeDataURL(trimmed),
              FileManager.default.fileExists(atPath: url.path) else {
            LogStore.shared.warn("playSound 未找到音频文件: \(trimmed)")
            return false
        }
        return SoundAlertPlayer.shared.play(url: url)
    }

    /// 立即停止正在播放的提示音
    func stopSound() {
        SoundAlertPlayer.shared.stop()
    }

    /// 原生汉字转拼音（基于 CFStringTransform，0 体积依赖；JS 调用: sys.pinyin(text, withTone?)）
    func pinyin() -> String {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard let first = args.first, !first.isUndefined, !first.isNull,
              let text = first.toString(), !text.isEmpty else {
            return ""
        }
        let withTone = (args.count >= 2 && !args[1].isUndefined && !args[1].isNull) ? args[1].toBool() : false
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        if !withTone {
            CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        }
        return mutable as String
    }

    private static func base32Decode(_ input: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt32] = [:]
        for (i, ch) in alphabet.enumerated() {
            lookup[ch] = UInt32(i)
        }
        let cleaned = input.uppercased().filter { lookup[$0] != nil }
        guard !cleaned.isEmpty else { return nil }

        var buffer: UInt32 = 0
        var bitsLeft = 0
        var out = Data()
        for ch in cleaned {
            guard let val = lookup[ch] else { continue }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                let byte = UInt8((buffer >> bitsLeft) & 0xff)
                out.append(byte)
            }
        }
        return out
    }
}

// MARK: - 2. 沙盒安全文件系统桥接 (fs，根目录为 Documents/data/)

@objc protocol JSFileSystemExport: JSExport {
    func exists(_ path: String) -> Bool
    func read(_ path: String) -> String?
    func readBase64(_ path: String) -> String?
    func write() -> Bool
    func writeBase64() -> Bool
    func append() -> Bool
    func remove(_ path: String) -> Bool
    func list() -> [String]
    func popLine(_ path: String) -> String?
    func addUnique() -> Bool
    func readScript(_ name: String) -> String?
}

@objc final class JSFileSystemBridge: NSObject, JSFileSystemExport {
    private static let fileOpLock = NSRecursiveLock()
    private weak var scriptStore: ScriptStore?

    static func withFileLock<T>(_ body: () throws -> T) rethrows -> T {
        fileOpLock.lock()
        defer { fileOpLock.unlock() }
        return try body()
    }

    init(scriptStore: ScriptStore? = nil) {
        self.scriptStore = scriptStore
    }

    static var dataRootURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("data", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 校验并解析沙盒 Documents/data 下的相对路径，规范化层级并严格拦截越界目录穿越
    static func resolveSafeDataURL(_ relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty { return dataRootURL }

        var stack: [String] = []
        for rawSeg in trimmed.split(separator: "/") {
            let seg = String(rawSeg)
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                if stack.isEmpty { return nil }
                stack.removeLast()
            } else {
                stack.append(seg)
            }
        }

        let root = dataRootURL.standardizedFileURL
        if stack.isEmpty { return root }
        let normalizedRel = stack.joined(separator: "/")
        let target = root.appendingPathComponent(normalizedRel).standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")
        guard target.path.hasPrefix(rootPrefix) else { return nil }
        return target
    }

    func exists(_ path: String) -> Bool {
        guard let url = Self.resolveSafeDataURL(path) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func read(_ path: String) -> String? {
        guard let url = Self.resolveSafeDataURL(path), url != Self.dataRootURL else { return nil }
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func readBase64(_ path: String) -> String? {
        guard let url = Self.resolveSafeDataURL(path), url != Self.dataRootURL else { return nil }
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return data.base64EncodedString()
    }

    /// JS 调用: fs.write(path, content)
    func write() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let url = Self.resolveSafeDataURL(path),
              url != Self.dataRootURL else { return false }
        let content = args[1].isUndefined || args[1].isNull ? "" : (args[1].toString() ?? "")
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            LogStore.shared.error("fs.write(\(path)) 失败: \(error.localizedDescription)")
            return false
        }
    }

    /// JS 调用: fs.writeBase64(path, b64)
    func writeBase64() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let rawB64 = args[1].toString() else { return false }
        return Self.writeBase64File(relativePath: path, base64String: rawB64)
    }

    static func writeBase64File(relativePath: String, base64String: String) -> Bool {
        let cleanB64: String
        if let comma = base64String.firstIndex(of: ",") {
            cleanB64 = String(base64String[base64String.index(after: comma)...])
        } else {
            cleanB64 = base64String
        }
        guard let data = Data(base64Encoded: cleanB64, options: .ignoreUnknownCharacters) else { return false }
        return writeRawData(relativePath: relativePath, data: data)
    }

    static func writeRawData(relativePath: String, data: Data) -> Bool {
        guard let url = resolveSafeDataURL(relativePath), url != dataRootURL else { return false }
        fileOpLock.lock()
        defer { fileOpLock.unlock() }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            let extLower = url.pathExtension.lowercased()
            if relativePath.contains("template") || extLower == "png" || extLower == "jpg" || extLower == "jpeg" {
                VisionEngine.clearCaches()
            }
            return true
        } catch {
            LogStore.shared.error("写入二进制文件(\(relativePath))失败: \(error.localizedDescription)")
            return false
        }
    }

    /// JS 调用: fs.append(path, content)
    func append() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let url = Self.resolveSafeDataURL(path),
              url != Self.dataRootURL else { return false }
        let content = args[1].isUndefined || args[1].isNull ? "" : (args[1].toString() ?? "")
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                if let data = content.data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            } else {
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
            return true
        } catch {
            LogStore.shared.error("fs.append(\(path)) 失败: \(error.localizedDescription)")
            return false
        }
    }

    func remove(_ path: String) -> Bool {
        guard let url = Self.resolveSafeDataURL(path), url != Self.dataRootURL else { return false }
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return true
        } catch {
            return false
        }
    }

    /// 原生线程安全原子出队首行（供多线程 threads.start 并发抢账号队列 100% 零重复、零丢行）
    func popLine(_ path: String) -> String? {
        guard let url = Self.resolveSafeDataURL(path), url != Self.dataRootURL else { return nil }
        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst()
        let outText = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        try? outText.write(to: url, atomically: true, encoding: .utf8)
        return first
    }

    /// 原生线程安全原子去重追加（JS 调用: __fsNative.addUnique(path, item)）
    func addUnique() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let rawItem = args[1].toString() else { return false }
        let target = rawItem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty,
              let url = Self.resolveSafeDataURL(path),
              url != Self.dataRootURL else { return false }

        Self.fileOpLock.lock()
        defer { Self.fileOpLock.unlock() }
        if let raw = try? String(contentsOf: url, encoding: .utf8) {
            let existing = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if existing.contains(target) {
                return false
            }
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let lineData = Data((target + "\n").utf8)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(lineData)
            } else {
                try lineData.write(to: url, options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }

    /// JS 调用: fs.list(subDir?)
    func list() -> [String] {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        let sub = (args.first != nil && !args[0].isUndefined && !args[0].isNull) ? (args[0].toString() ?? "") : ""
        guard let url = Self.resolveSafeDataURL(sub) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.sorted() ?? []
    }

    /// 供 require("./xxx.js") 从 ScriptStore 或 Documents/data/modules 读取模块源码（支持嵌套子目录路径）
    func readScript(_ name: String) -> String? {
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("./") {
            clean.removeFirst(2)
        }
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return nil }

        let candidates = clean.hasSuffix(".js") ? [clean] : [clean + ".js", clean]
        let baseNameOnly = (clean as NSString).lastPathComponent
        let baseCandidates = baseNameOnly.hasSuffix(".js") ? [baseNameOnly] : [baseNameOnly + ".js", baseNameOnly]

        // 1. 优先精确匹配 modules/<subpath> 或 data/<subpath>
        for cand in candidates {
            if let txt = read("modules/" + cand) { return txt }
            if let txt = read(cand) { return txt }
        }

        // 2. 线程安全匹配手机内置离线脚本库 ScriptStore
        if let store = scriptStore {
            let snapshot = store.allScriptsSnapshot()
            for cand in candidates + baseCandidates {
                if let hit = snapshot.first(where: { $0.name == cand || $0.id == cand }) {
                    return hit.code
                }
            }
        }
        return nil
    }
}

// MARK: - 3. 原生加密哈希与编码桥接 (crypto: MD5 / SHA1 / SHA256 / SHA512 / HMAC-SHA256 / Base64)

@objc protocol JSCryptoExport: JSExport {
    func md5(_ text: String) -> String
    func sha1(_ text: String) -> String
    func sha256(_ text: String) -> String
    func sha512(_ text: String) -> String
    func digest() -> String
    func hmacSHA256() -> String
    func base64Encode(_ text: String) -> String
    func base64Decode(_ b64: String) -> String
}

@objc final class JSCryptoBridge: NSObject, JSCryptoExport {
    static func md5Hex(of data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 64KB 恒定内存流式计算任意大文件 MD5
    static func streamingMD5Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var ctx = CC_MD5_CTX()
        CC_MD5_Init(&ctx)
        while true {
            let stop: Bool = autoreleasepool {
                let chunk: Data
                if #available(iOS 13.4, *) {
                    chunk = (try? handle.read(upToCount: 65536)) ?? Data()
                } else {
                    chunk = handle.readData(ofLength: 65536)
                }
                if chunk.isEmpty { return true }
                chunk.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        CC_MD5_Update(&ctx, base, CC_LONG(chunk.count))
                    }
                }
                return false
            }
            if stop { break }
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        CC_MD5_Final(&digest, &ctx)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func md5(_ text: String) -> String {
        Self.md5Hex(of: Data(text.utf8))
    }

    func sha1(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func sha256(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func sha512(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA512(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 通用哈希函数: crypto.digest(alg, text) / crypto.hash(alg, text)，支持 md5 / sha1 / sha256 / sha384 / sha512
    func digest() -> String {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2 else { return "" }
        let alg = (args[0].toString() ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "")
        let text = args[1].toString() ?? ""
        switch alg {
        case "md5":
            return md5(text)
        case "sha1":
            return sha1(text)
        case "sha256":
            return sha256(text)
        case "sha384":
            let data = Data(text.utf8)
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA384_DIGEST_LENGTH))
            data.withUnsafeBytes { ptr in
                _ = CC_SHA384(ptr.baseAddress, CC_LONG(data.count), &digest)
            }
            return digest.map { String(format: "%02x", $0) }.joined()
        case "sha512":
            return sha512(text)
        default:
            LogStore.shared.warn("crypto.hash 不支持的算法: \(alg)")
            return ""
        }
    }

    /// JS 调用: crypto.hmacSHA256(message, secretKey)
    func hmacSHA256() -> String {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2 else { return "" }
        let msg = Data((args[0].toString() ?? "").utf8)
        let key = Data((args[1].toString() ?? "").utf8)
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { kPtr in
            msg.withUnsafeBytes { mPtr in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), kPtr.baseAddress, key.count, mPtr.baseAddress, msg.count, &mac)
            }
        }
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    func base64Encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    func base64Decode(_ b64: String) -> String {
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
