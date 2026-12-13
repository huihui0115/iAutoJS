//
//  SystemFSBridge.swift
//  iAutoJS 原生系统增强与安全文件桥接：剪贴板、系统相册导入(图片/视频)、RFC6238 2FA TOTP、震动与沙盒文件队列
//

import AudioToolbox
import CommonCrypto
import Foundation
import JavaScriptCore
import Photos
import UIKit

// MARK: - 1. 原生系统工具桥接 (sys)

@objc protocol JSSystemExport: JSExport {
    func getClipboard() -> String
    func setClipboard(_ text: String) -> Bool
    func vibrate()
    func saveToAlbum(_ source: String) -> Bool
    func totp(_ secret: String) -> String
    func totpRemaining() -> Int
}

@objc final class JSSystemBridge: NSObject, JSSystemExport {

    func getClipboard() -> String {
        var result = ""
        let work = {
            result = UIPasteboard.general.string ?? ""
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
        return result
    }

    func setClipboard(_ text: String) -> Bool {
        let work = {
            UIPasteboard.general.string = text
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
        return true
    }

    func vibrate() {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    /// 支持将网络 URL (http/https 视频或图片)、Documents/data 沙盒相对路径、或 data:image Base64 存入系统相册
    func saveToAlbum(_ source: String) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // 1. 确认相册写入权限
        let authSem = DispatchSemaphore(value: 0)
        var authorized = false
        if #available(iOS 14, *) {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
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
            LogStore.shared.error("saveToAlbum 失败：未获得系统相册写入权限")
            return false
        }

        // 2. 准备本地临时文件或路径
        var tempCleanupURL: URL?
        defer {
            if let tmp = tempCleanupURL {
                try? FileManager.default.removeItem(at: tmp)
            }
        }

        let targetFileURL: URL
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            guard let remoteURL = URL(string: trimmed) else { return false }
            let dlSem = DispatchSemaphore(value: 0)
            var downloadedURL: URL?
            let ext = remoteURL.pathExtension.isEmpty ? "mp4" : remoteURL.pathExtension
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("iauto_\(UUID().uuidString).\(ext)")

            let task = URLSession.shared.downloadTask(with: remoteURL) { tmpURL, _, err in
                if err == nil, let tmpURL = tmpURL {
                    try? FileManager.default.moveItem(at: tmpURL, to: dest)
                    downloadedURL = dest
                }
                dlSem.signal()
            }
            task.resume()
            _ = dlSem.wait(timeout: .now() + 60.0)
            guard let dl = downloadedURL else {
                LogStore.shared.error("saveToAlbum 下载远程媒体失败: \(trimmed)")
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
            guard let localURL = JSFileSystemBridge.resolveSafeDataURL(trimmed),
                  FileManager.default.fileExists(atPath: localURL.path) else {
                LogStore.shared.error("saveToAlbum 未找到本地文件: \(trimmed)")
                return false
            }
            targetFileURL = localURL
        }

        // 3. 写入 PHPhotoLibrary
        let extLower = targetFileURL.pathExtension.lowercased()
        let isVideo = ["mp4", "mov", "m4v"].contains(extLower)
        let saveSem = DispatchSemaphore(value: 0)
        var saveOk = false

        PHPhotoLibrary.shared().performChanges({
            if isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: targetFileURL)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: targetFileURL)
            }
        }, completionHandler: { ok, err in
            saveOk = ok
            if let err = err {
                LogStore.shared.error("写入系统相册失败: \(err.localizedDescription)")
            }
            saveSem.signal()
        })
        _ = saveSem.wait(timeout: .now() + 20.0)
        return saveOk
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
    func write() -> Bool
    func append() -> Bool
    func remove(_ path: String) -> Bool
    func list() -> [String]
    func readScript(_ name: String) -> String?
}

@objc final class JSFileSystemBridge: NSObject, JSFileSystemExport {
    private weak var scriptStore: ScriptStore?

    init(scriptStore: ScriptStore? = nil) {
        self.scriptStore = scriptStore
    }

    static var dataRootURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("data", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 校验并解析沙盒 Documents/data 下的相对路径，拦截 .. 目录穿越
    static func resolveSafeDataURL(_ relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty { return dataRootURL }
        let parts = trimmed.split(separator: "/")
        if parts.contains("..") { return nil }

        let root = dataRootURL.standardizedFileURL
        let target = root.appendingPathComponent(trimmed).standardizedFileURL
        guard target.path.hasPrefix(root.path) else { return nil }
        return target
    }

    func exists(_ path: String) -> Bool {
        guard let url = Self.resolveSafeDataURL(path) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func read(_ path: String) -> String? {
        guard let url = Self.resolveSafeDataURL(path) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// JS 调用: fs.write(path, content)
    func write() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let url = Self.resolveSafeDataURL(path) else { return false }
        let content = args[1].isUndefined || args[1].isNull ? "" : (args[1].toString() ?? "")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            LogStore.shared.error("fs.write(\(path)) 失败: \(error.localizedDescription)")
            return false
        }
    }

    /// JS 调用: fs.append(path, content)
    func append() -> Bool {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        guard args.count >= 2,
              let path = args[0].toString(),
              let url = Self.resolveSafeDataURL(path) else { return false }
        let content = args[1].isUndefined || args[1].isNull ? "" : (args[1].toString() ?? "")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                if let data = content.data(using: .utf8) {
                    handle.write(data)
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
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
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

    /// 供 require("./xxx.js") 从 ScriptStore 或 Documents/data/modules 读取模块源码
    func readScript(_ name: String) -> String? {
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("./") { clean.removeFirst(2) }
        let candidates = clean.hasSuffix(".js") ? [clean] : [clean + ".js", clean]

        if let store = scriptStore {
            for cand in candidates {
                if let hit = store.scripts.first(where: { $0.name == cand || $0.id == cand }) {
                    return hit.code
                }
            }
        }
        for cand in candidates {
            if let txt = read(cand) { return txt }
            if let txt = read("modules/" + cand) { return txt }
        }
        return nil
    }
}
