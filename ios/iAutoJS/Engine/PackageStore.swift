//
//  PackageStore.swift
//  iAutoJS v0.5.0 加密脚本包存储、服务器按编号下载安装、IAPKG1 对称流加解密与 ui.json 动态表单配置管理
//  （手机端严禁落盘明文 JS 或查看/编辑源码，仅通过 bundle.iaenc 内存解码运行）
//

import Combine
import CommonCrypto
import Foundation
import Security

/// 已安装脚本包清单 (manifest.json)
struct InstalledPackageManifest: Identifiable, Codable, Equatable {
    var formatVersion: Int = 1
    var code: String
    var name: String
    var version: String
    var description: String
    var main: String
    var files: [String]
    var updatedAt: String

    var id: String { code }

    func toDictionary() -> [String: Any] {
        [
            "formatVersion": formatVersion,
            "code": code,
            "name": name,
            "version": version,
            "description": description,
            "main": main,
            "files": files,
            "updatedAt": updatedAt
        ]
    }
}

/// ui.json 动态表单单项控件定义
struct PackageUIField: Identifiable {
    let type: String       // "switch" | "text" | "number" | "select" | "textarea" | "label"
    let key: String
    let label: String
    let placeholder: String
    let options: [String]
    let defaultValue: Any?
    let min: Double?
    let max: Double?

    var id: String { key.isEmpty ? "\(type)_\(label)" : key }

    static func parse(from dict: [String: Any], index: Int) -> PackageUIField {
        let rawType = ((dict["type"] as? String) ?? "text").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = ((dict["key"] as? String) ?? (rawType == "label" ? "__label_\(index)" : "field_\(index)")).trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (dict["label"] as? String) ?? key
        let placeholder = (dict["placeholder"] as? String) ?? ""
        let opts = (dict["options"] as? [Any])?.map { String(describing: $0) } ?? []
        let defVal = dict["default"]
        let minVal = (dict["min"] as? NSNumber)?.doubleValue
        let maxVal = (dict["max"] as? NSNumber)?.doubleValue
        return PackageUIField(
            type: rawType,
            key: key,
            label: label,
            placeholder: placeholder,
            options: opts,
            defaultValue: defVal,
            min: minVal,
            max: maxVal
        )
    }
}

/// ui.json 动态参数配置页完整定义
struct PackageUISchema {
    let title: String
    let subtitle: String
    let items: [PackageUIField]

    static func parse(from data: Data?, fallbackTitle: String) -> PackageUISchema {
        guard let data = data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return PackageUISchema(title: fallbackTitle, subtitle: "", items: [])
        }
        let title = (root["title"] as? String) ?? fallbackTitle
        let subtitle = (root["subtitle"] as? String) ?? (root["description"] as? String) ?? ""
        let rawItems = (root["items"] as? [[String: Any]]) ?? []
        let parsed = rawItems.enumerated().map { idx, item in
            PackageUIField.parse(from: item, index: idx)
        }
        return PackageUISchema(title: title, subtitle: subtitle, items: parsed)
    }
}

/// 加密脚本包管理器
final class PackageStore: ObservableObject {
    private static let serverURLKey = "com.iautojs.pkg.serverBaseURL"
    private static let lastCodeKey = "com.iautojs.pkg.lastInputCode"
    private static let selectedPkgKey = "com.iautojs.pkg.selectedCode"
    private static let bundleMagicV2 = Data("IAPKG2".utf8)
    private static let legacyMagicV1 = Data("IAPKG1".utf8)
    private static let legacySeedV1 = "IAUTOJS_PKG_V1_KEY_2026"
    private static let pbkdf2Rounds: UInt32 = 12_000

    /// 运行时动态混淆还原 V2 根密钥材料（不在二进制 __cstring 段暴露任何可读字符串常量）
    private static func deriveRootSecretBytes() -> [UInt8] {
        let mask: [UInt8] = [
            0x5A, 0xA5, 0x3C, 0xC3, 0x7E, 0x81, 0x19, 0xE6,
            0x4B, 0xB4, 0x2D, 0xD2, 0x6F, 0x90, 0x08, 0xF7
        ]
        let obf: [UInt8] = [
            0x13, 0xE4, 0x69, 0x97, 0x31, 0xDE, 0x53, 0xB5,
            0x14, 0xE4, 0x66, 0x95, 0x30, 0xC6, 0x3A, 0xA8,
            0x1B, 0xE0, 0x7D, 0x87, 0x21, 0xB3, 0x29, 0xD4,
            0x7D, 0xEB, 0x60, 0x93, 0x2C, 0xCF, 0x43, 0xC6
        ]
        var out = [UInt8](repeating: 0, count: obf.count)
        for i in 0..<obf.count {
            out[i] = obf[i] ^ mask[i & 15]
        }
        return out
    }

    @Published var packageServerBaseURL: String {
        didSet {
            UserDefaults.standard.set(packageServerBaseURL, forKey: Self.serverURLKey)
        }
    }

    @Published var lastInputCode: String {
        didSet {
            UserDefaults.standard.set(lastInputCode, forKey: Self.lastCodeKey)
        }
    }

    @Published var selectedPackageCode: String {
        didSet {
            UserDefaults.standard.set(selectedPackageCode, forKey: Self.selectedPkgKey)
        }
    }

    @Published private(set) var packages: [InstalledPackageManifest] = []
    @Published private(set) var isDownloading: Bool = false
    @Published private(set) var downloadStatusMessage: String = ""

    private let ioLock = NSLock()
    private let downloadStateLock = NSLock()
    private var downloadBusyFlag: Bool = false
    private var snapshotCache: [InstalledPackageManifest] = []

    func packagesSnapshot() -> [InstalledPackageManifest] {
        ioLock.lock()
        defer { ioLock.unlock() }
        return snapshotCache
    }

    static var packagesRootURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("packages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        self.packageServerBaseURL = UserDefaults.standard.string(forKey: Self.serverURLKey) ?? "http://192.168.1.100:9100"
        self.lastInputCode = UserDefaults.standard.string(forKey: Self.lastCodeKey) ?? "1001"
        self.selectedPackageCode = UserDefaults.standard.string(forKey: Self.selectedPkgKey) ?? ""
        reloadInstalledPackages()
        if packagesSnapshot().isEmpty {
            seedBuiltinEncryptedDemoPackage()
            reloadInstalledPackages()
        }
    }

    // MARK: - 安全路径校验

    static func sanitizePackageCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    static func packageDirectoryURL(forCode code: String) -> URL? {
        guard let safe = sanitizePackageCode(code) else { return nil }
        let root = packagesRootURL.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")
        let dir = root.appendingPathComponent(safe, isDirectory: true).standardizedFileURL
        guard dir.path.hasPrefix(rootPrefix) else { return nil }
        return dir
    }

    static func resolveSafeFileInPackage(pkgDir: URL, relativePath: String) -> URL? {
        let clean = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return nil }
        var stack: [String] = []
        for segSub in clean.split(separator: "/") {
            let seg = String(segSub)
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." { return nil }
            stack.append(seg)
        }
        guard !stack.isEmpty else { return nil }
        let root = pkgDir.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")
        let target = root.appendingPathComponent(stack.joined(separator: "/")).standardizedFileURL
        guard target.path.hasPrefix(rootPrefix) else { return nil }
        return target
    }

    // MARK: - IAPKG2 (PBKDF2-SHA256 + 随机盐 AES-256-CBC + Encrypt-then-HMAC-SHA256 防篡改认证加密，平滑兼容旧版 IAPKG1)

    private static func deriveKeysV2(code: String, salt: Data) -> (encKey: Data, macKey: Data)? {
        var pwdBytes = deriveRootSecretBytes()
        pwdBytes.append(contentsOf: ":\(code)".utf8)
        var derived = [UInt8](repeating: 0, count: 64)
        let status = pwdBytes.withUnsafeBytes { pwdPtr -> Int32 in
            salt.withUnsafeBytes { saltPtr -> Int32 in
                guard let pBase = pwdPtr.bindMemory(to: Int8.self).baseAddress,
                      let sBase = saltPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pBase,
                    pwdBytes.count,
                    sBase,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    pbkdf2Rounds,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return (Data(derived[0..<32]), Data(derived[32..<64]))
    }

    private static func computeHmacV2(macKey: Data, code: String, salt: Data, iv: Data, cipher: Data) -> Data {
        var ctx = CCHmacContext()
        macKey.withUnsafeBytes { kPtr in
            CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), kPtr.baseAddress, macKey.count)
        }
        for part in [bundleMagicV2, Data(code.utf8), salt, iv, cipher] {
            part.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress, part.count > 0 {
                    CCHmacUpdate(&ctx, base, part.count)
                }
            }
        }
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CCHmacFinal(&ctx, &out)
        return Data(out)
    }

    private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= (a[i] ^ b[i])
        }
        return diff == 0
    }

    private static func aes256CBC(operation: CCOperation, key: Data, iv: Data, input: Data) -> Data? {
        let outCap = input.count + kCCBlockSizeAES128
        var outBuf = Data(count: outCap)
        var outLen: size_t = 0
        let status = outBuf.withUnsafeMutableBytes { outPtr -> CCCryptorStatus in
            key.withUnsafeBytes { keyPtr -> CCCryptorStatus in
                iv.withUnsafeBytes { ivPtr -> CCCryptorStatus in
                    input.withUnsafeBytes { inPtr -> CCCryptorStatus in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            kCCKeySizeAES256,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            input.count,
                            outPtr.baseAddress,
                            outCap,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        outBuf.count = outLen
        return outBuf
    }

    private static func legacyXorTransformV1(_ payload: Data, code: String) -> Data {
        var out = Data(count: payload.count)
        let total = payload.count
        guard total > 0 else { return out }

        payload.withUnsafeBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw in
                guard let inBase = inRaw.bindMemory(to: UInt8.self).baseAddress,
                      let outBase = outRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                var offset = 0
                var blockIdx = 0
                var keyBlock = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))

                while offset < total {
                    let seedData = Data("\(legacySeedV1):\(code):\(blockIdx)".utf8)
                    seedData.withUnsafeBytes { sPtr in
                        _ = CC_SHA256(sPtr.baseAddress, CC_LONG(seedData.count), &keyBlock)
                    }
                    let chunk = min(32, total - offset)
                    for i in 0..<chunk {
                        outBase[offset + i] = inBase[offset + i] ^ keyBlock[i]
                    }
                    offset += chunk
                    blockIdx += 1
                }
            }
        }
        return out
    }

    static func encryptBundleIAENC(main: String, modules: [String: String], code: String) -> Data? {
        let obj: [String: Any] = [
            "format": 2,
            "main": main,
            "modules": modules
        ]
        guard let plainJSON = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
            return nil
        }
        var saltBytes = [UInt8](repeating: 0, count: 16)
        var ivBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, 16, &saltBytes) == errSecSuccess,
              SecRandomCopyBytes(kSecRandomDefault, 16, &ivBytes) == errSecSuccess else {
            return nil
        }
        let salt = Data(saltBytes)
        let iv = Data(ivBytes)
        guard let keys = deriveKeysV2(code: code, salt: salt),
              let cipher = aes256CBC(operation: CCOperation(kCCEncrypt), key: keys.encKey, iv: iv, input: plainJSON) else {
            return nil
        }
        let tag = computeHmacV2(macKey: keys.macKey, code: code, salt: salt, iv: iv, cipher: cipher)

        var result = Data(capacity: 6 + 16 + 16 + 32 + cipher.count)
        result.append(bundleMagicV2)
        result.append(salt)
        result.append(iv)
        result.append(tag)
        result.append(cipher)
        return result
    }

    static func decryptBundleIAENC(data: Data, code: String) -> (main: String, modules: [String: String])? {
        let plain: Data
        if data.count > (6 + 16 + 16 + 32) && data.prefix(6) == bundleMagicV2 {
            let salt = data.subdata(in: 6..<22)
            let iv = data.subdata(in: 22..<38)
            let tag = data.subdata(in: 38..<70)
            let cipher = data.subdata(in: 70..<data.count)
            guard cipher.count % 16 == 0,
                  let keys = deriveKeysV2(code: code, salt: salt) else {
                return nil
            }
            let expectedTag = computeHmacV2(macKey: keys.macKey, code: code, salt: salt, iv: iv, cipher: cipher)
            guard constantTimeEquals(tag, expectedTag),
                  let dec = aes256CBC(operation: CCOperation(kCCDecrypt), key: keys.encKey, iv: iv, input: cipher) else {
                return nil
            }
            plain = dec
        } else if data.count > legacyMagicV1.count && data.prefix(legacyMagicV1.count) == legacyMagicV1 {
            let cipher = Data(data.dropFirst(legacyMagicV1.count))
            plain = legacyXorTransformV1(cipher, code: code)
        } else {
            return nil
        }

        guard let obj = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let modules = obj["modules"] as? [String: String],
              !modules.isEmpty else {
            return nil
        }
        let mainEntry = (obj["main"] as? String) ?? "src/main.js"
        return (main: mainEntry, modules: modules)
    }

    // MARK: - 已安装包扫描、删除与配置读写

    func reloadInstalledPackages() {
        ioLock.lock()
        let root = Self.packagesRootURL
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var loaded: [InstalledPackageManifest] = []
        for dir in dirs {
            let mfURL = dir.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: mfURL),
               var mf = try? JSONDecoder().decode(InstalledPackageManifest.self, from: data) {
                if let dirCode = Self.sanitizePackageCode(dir.lastPathComponent) {
                    mf.code = dirCode
                }
                loaded.append(mf)
            }
        }
        loaded.sort { $0.code < $1.code }
        snapshotCache = loaded
        ioLock.unlock()

        let apply = {
            self.packages = loaded
            if self.selectedPackageCode.isEmpty || !loaded.contains(where: { $0.code == self.selectedPackageCode }) {
                self.selectedPackageCode = loaded.first?.code ?? ""
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func deletePackage(code: String) {
        guard let pkgDir = Self.packageDirectoryURL(forCode: code) else { return }
        ioLock.lock()
        try? FileManager.default.removeItem(at: pkgDir)
        ioLock.unlock()
        LogStore.shared.info("已删除脚本包 #\(code)")
        reloadInstalledPackages()
    }

    func loadUISchema(forCode code: String) -> PackageUISchema {
        let fallback = packagesSnapshot().first(where: { $0.code == code })?.name ?? "脚本 #\(code)"
        guard let pkgDir = Self.packageDirectoryURL(forCode: code) else {
            return PackageUISchema(title: fallback, subtitle: "", items: [])
        }
        let uiURL = pkgDir.appendingPathComponent("ui.json")
        ioLock.lock()
        let data = try? Data(contentsOf: uiURL)
        ioLock.unlock()
        return PackageUISchema.parse(from: data, fallbackTitle: fallback)
    }

    private static func normalizeConfigValue(_ raw: Any?, for field: PackageUIField) -> Any {
        guard let raw = raw, !(raw is NSNull) else {
            switch field.type {
            case "switch": return false
            case "number": return 0
            case "select": return field.options.first ?? ""
            default: return ""
            }
        }
        switch field.type {
        case "switch":
            if let b = raw as? Bool { return b }
            if let n = raw as? NSNumber { return n.boolValue }
            if let s = raw as? String { return ["true", "1", "yes", "on"].contains(s.lowercased()) }
            return false
        case "number":
            if let n = raw as? NSNumber { return n }
            if let s = raw as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
                return d
            }
            return 0
        case "select":
            let s = String(describing: raw)
            if !field.options.isEmpty && !field.options.contains(s) {
                return field.options.first ?? s
            }
            return s
        default:
            return String(describing: raw)
        }
    }

    func loadMergedUserConfig(forCode code: String) -> [String: Any] {
        let schema = loadUISchema(forCode: code)
        var merged: [String: Any] = [:]
        var fieldsByKey: [String: PackageUIField] = [:]
        for item in schema.items where item.type != "label" && !item.key.isEmpty {
            fieldsByKey[item.key] = item
            merged[item.key] = Self.normalizeConfigValue(item.defaultValue, for: item)
        }

        if let pkgDir = Self.packageDirectoryURL(forCode: code) {
            let cfgURL = pkgDir.appendingPathComponent("user_config.json")
            ioLock.lock()
            let data = try? Data(contentsOf: cfgURL)
            ioLock.unlock()
            if let data = data,
               let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for (k, v) in saved where !(v is NSNull) {
                    if let field = fieldsByKey[k] {
                        merged[k] = Self.normalizeConfigValue(v, for: field)
                    } else {
                        merged[k] = v
                    }
                }
            }
        }
        return merged
    }

    @discardableResult
    func saveUserConfig(forCode code: String, values: [String: Any]) -> Bool {
        let sanitized = values.filter { !($0.value is NSNull) }
        guard let pkgDir = Self.packageDirectoryURL(forCode: code),
              JSONSerialization.isValidJSONObject(sanitized),
              let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted]) else {
            return false
        }
        let cfgURL = pkgDir.appendingPathComponent("user_config.json")
        ioLock.lock()
        defer { ioLock.unlock() }
        do {
            try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
            try data.write(to: cfgURL, options: .atomic)
            return true
        } catch {
            LogStore.shared.error("保存脚本包 #\(code) 参数配置失败: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 从服务器输入编号下载安装 (GET <server>/packages/<code>/manifest.json)

    static func normalizeServerHTTPBase(_ rawURL: String) -> String {
        var s = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if s.lowercased().hasPrefix("ws://") {
            s = "http://" + String(s.dropFirst(5))
        } else if s.lowercased().hasPrefix("wss://") {
            s = "https://" + String(s.dropFirst(6))
        } else if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "http://" + s
        }
        if var comps = URLComponents(string: s), comps.host != nil {
            comps.query = nil
            comps.fragment = nil
            var path = comps.path
            if let wsRange = path.range(of: "/ws/") {
                path = String(path[..<wsRange.lowerBound])
            } else if path.hasSuffix("/ws") {
                path = String(path.dropLast(3))
            }
            if let pkgRange = path.range(of: "/packages/") {
                path = String(path[..<pkgRange.lowerBound])
            } else if path.hasSuffix("/packages") {
                path = String(path.dropLast(9))
            }
            while path.hasSuffix("/") {
                path.removeLast()
            }
            comps.path = path
            if let built = comps.string {
                s = built
            }
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    func downloadAndInstallPackage(
        byCode rawCode: String,
        serverBaseOverride: String? = nil,
        authToken: String? = nil,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        let invokeCompletionOnMain: (Bool, String) -> Void = { ok, msg in
            guard let cb = completion else { return }
            if Thread.isMainThread {
                cb(ok, msg)
            } else {
                DispatchQueue.main.async { cb(ok, msg) }
            }
        }

        guard let safeCode = Self.sanitizePackageCode(rawCode) else {
            let msg = "脚本编号格式无效（仅支持字母、数字、横线）"
            DispatchQueue.main.async { self.downloadStatusMessage = "⚠️ " + msg }
            invokeCompletionOnMain(false, msg)
            return
        }

        let base = Self.normalizeServerHTTPBase(serverBaseOverride ?? packageServerBaseURL)
        guard !base.isEmpty, URL(string: base) != nil else {
            let msg = "服务器地址格式无效"
            DispatchQueue.main.async { self.downloadStatusMessage = "⚠️ " + msg }
            invokeCompletionOnMain(false, msg)
            return
        }

        downloadStateLock.lock()
        if downloadBusyFlag {
            downloadStateLock.unlock()
            invokeCompletionOnMain(false, "已有脚本包正在下载中，请稍候")
            return
        }
        downloadBusyFlag = true
        downloadStateLock.unlock()

        DispatchQueue.main.async {
            self.lastInputCode = safeCode
            if let override = serverBaseOverride, !override.isEmpty {
                self.packageServerBaseURL = base
            }
            self.isDownloading = true
            self.downloadStatusMessage = "正在连接服务器拉取脚本 #\(safeCode)..."
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let finish: (Bool, String) -> Void = { ok, msg in
                self.downloadStateLock.lock()
                self.downloadBusyFlag = false
                self.downloadStateLock.unlock()
                if ok {
                    LogStore.shared.info("脚本包 #\(safeCode) 下载安装成功: \(msg)")
                } else {
                    LogStore.shared.error("脚本包 #\(safeCode) 下载失败: \(msg)")
                }
                DispatchQueue.main.async {
                    self.isDownloading = false
                    self.downloadStatusMessage = (ok ? "✅ " : "⚠️ ") + msg
                    if ok {
                        self.selectedPackageCode = safeCode
                    }
                    completion?(ok, msg)
                }
            }

            guard let manifestURL = URL(string: "\(base)/packages/\(safeCode)/manifest.json") else {
                finish(false, "无法构造清单 URL")
                return
            }

            guard let mfData = Self.syncFetchData(url: manifestURL, authToken: authToken, timeoutSec: 12),
                  var mf = try? JSONDecoder().decode(InstalledPackageManifest.self, from: mfData) else {
                finish(false, "未找到编号 #\(safeCode) 或服务器未响应 (\(base))")
                return
            }
            // 强制将清单内的编号对齐为请求的目录编号，杜绝服务端 manifest.code 不一致引发后续找不到包
            mf.code = safeCode

            if mf.files.isEmpty {
                mf.files = ["ui.json", "bundle.iaenc"]
            }
            if !mf.files.contains("bundle.iaenc") {
                mf.files.append("bundle.iaenc")
            }

            guard let pkgDir = Self.packageDirectoryURL(forCode: safeCode) else {
                finish(false, "本地包目录创建失败")
                return
            }

            // 下载所有包文件（保留已存在的 user_config.json 不被覆盖）
            var downloadedFiles: [(URL, Data)] = []
            for relFile in mf.files {
                if relFile == "manifest.json" || relFile == "user_config.json" { continue }
                guard let destURL = Self.resolveSafeFileInPackage(pkgDir: pkgDir, relativePath: relFile) else {
                    finish(false, "包清单包含非法路径: \(relFile)")
                    return
                }
                let encodedRel = relFile.split(separator: "/")
                    .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                    .joined(separator: "/")
                guard let fileURL = URL(string: "\(base)/packages/\(safeCode)/\(encodedRel)") else {
                    finish(false, "文件 URL 无效: \(relFile)")
                    return
                }
                DispatchQueue.main.async {
                    self.downloadStatusMessage = "正在下载 #\(safeCode): \(relFile)..."
                }
                guard let fileData = Self.syncFetchData(url: fileURL, authToken: authToken, timeoutSec: 25) else {
                    if relFile == "ui.json" {
                        downloadedFiles.append((destURL, Data("{}".utf8)))
                        continue
                    }
                    finish(false, "下载组件失败: \(relFile)")
                    return
                }
                if relFile == "bundle.iaenc" {
                    guard Self.decryptBundleIAENC(data: fileData, code: safeCode) != nil else {
                        finish(false, "bundle.iaenc 校验或解密失败（包编号不匹配或文件损坏）")
                        return
                    }
                }
                downloadedFiles.append((destURL, fileData))
            }

            self.ioLock.lock()
            do {
                try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
                let oldImagesDir = pkgDir.appendingPathComponent("images", isDirectory: true)
                if FileManager.default.fileExists(atPath: oldImagesDir.path) {
                    try? FileManager.default.removeItem(at: oldImagesDir)
                }
                for (destURL, data) in downloadedFiles {
                    try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: destURL, options: .atomic)
                }
                let savedMfData = try JSONEncoder().encode(mf)
                try savedMfData.write(to: pkgDir.appendingPathComponent("manifest.json"), options: .atomic)
                self.ioLock.unlock()
            } catch {
                self.ioLock.unlock()
                finish(false, "写入本地沙盒失败: \(error.localizedDescription)")
                return
            }

            self.reloadInstalledPackages()
            finish(true, "已安装《\(mf.name)》v\(mf.version)")
        }
    }

    private static func syncFetchData(url: URL, authToken: String? = nil, timeoutSec: Double) -> Data? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
        req.httpMethod = "GET"
        if let tk = authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tk.isEmpty {
            req.setValue("Bearer \(tk)", forHTTPHeaderField: "Authorization")
            req.setValue(tk, forHTTPHeaderField: "X-IAuto-Token")
        }
        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            if err == nil,
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let data = data {
                outData = data
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeoutSec + 1.0) == .timedOut {
            task.cancel()
        }
        return outData
    }

    // MARK: - 局域网直接推送安装打包脚本（供电脑端 VS Code / CLI 一键安装进手机列表）

    func installPushedPackage(payload: [String: Any]) -> (Bool, String) {
        let rawCode = (payload["code"] as? String)
            ?? ((payload["manifest"] as? [String: Any])?["code"] as? String)
            ?? ""
        guard let safeCode = Self.sanitizePackageCode(rawCode),
              let pkgDir = Self.packageDirectoryURL(forCode: safeCode) else {
            return (false, "缺少合法的脚本包编号 code")
        }

        let mfDict = (payload["manifest"] as? [String: Any]) ?? payload
        let name = (mfDict["name"] as? String) ?? "脚本 #\(safeCode)"
        let version = (mfDict["version"] as? String) ?? "1.0.0"
        let desc = (mfDict["description"] as? String) ?? ""
        let mainEntry = (mfDict["main"] as? String) ?? "src/main.js"

        // 支持直接传加密好的 bundleBase64 或传 modules 内存字典现场加密为 bundle.iaenc
        let bundleData: Data
        if let b64 = payload["bundleBase64"] as? String,
           let raw = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
           Self.decryptBundleIAENC(data: raw, code: safeCode) != nil {
            bundleData = raw
        } else if let modules = payload["modules"] as? [String: String],
                  !modules.isEmpty,
                  let enc = Self.encryptBundleIAENC(main: mainEntry, modules: modules, code: safeCode) {
            bundleData = enc
        } else {
            return (false, "脚本包缺少有效的 bundle.iaenc 或 modules 数据")
        }

        var uiData = Data("{}".utf8)
        if let uiStr = payload["uiJsonText"] as? String, let d = uiStr.data(using: .utf8) {
            uiData = d
        } else if let uiObj = payload["ui"] as? [String: Any],
                  let d = try? JSONSerialization.data(withJSONObject: uiObj, options: [.prettyPrinted]) {
            uiData = d
        }

        let imagesMap = (payload["imagesBase64"] as? [String: String]) ?? [:]
        var fileList = ["ui.json", "bundle.iaenc"]

        ioLock.lock()
        do {
            try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
            let imgRoot = pkgDir.appendingPathComponent("images", isDirectory: true)
            if FileManager.default.fileExists(atPath: imgRoot.path) {
                try? FileManager.default.removeItem(at: imgRoot)
            }
            try bundleData.write(to: pkgDir.appendingPathComponent("bundle.iaenc"), options: .atomic)
            try uiData.write(to: pkgDir.appendingPathComponent("ui.json"), options: .atomic)

            for (imgRel, b64) in imagesMap {
                let normRel = imgRel.hasPrefix("images/") ? imgRel : "images/\(imgRel)"
                if let dest = Self.resolveSafeFileInPackage(pkgDir: pkgDir, relativePath: normRel),
                   let imgData = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try imgData.write(to: dest, options: .atomic)
                    fileList.append(normRel)
                }
            }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let manifest = InstalledPackageManifest(
                formatVersion: 1,
                code: safeCode,
                name: name,
                version: version,
                description: desc,
                main: mainEntry,
                files: fileList,
                updatedAt: formatter.string(from: Date())
            )
            let mfBytes = try JSONEncoder().encode(manifest)
            try mfBytes.write(to: pkgDir.appendingPathComponent("manifest.json"), options: .atomic)
            ioLock.unlock()
        } catch {
            ioLock.unlock()
            return (false, "写入安装包失败: \(error.localizedDescription)")
        }

        reloadInstalledPackages()
        DispatchQueue.main.async {
            self.selectedPackageCode = safeCode
        }
        LogStore.shared.info("局域网已推送安装加密脚本包 #\(safeCode)《\(name)》")
        return (true, safeCode)
    }

    // MARK: - 准备脚本包内存解密执行上下文

    func prepareExecutionContext(
        forCode code: String,
        overrideUIConfig: [String: Any]? = nil
    ) -> Result<(entrySource: String, displayName: String, context: JSExecutionPackageContext), NSError> {
        guard let safeCode = Self.sanitizePackageCode(code),
              let pkgDir = Self.packageDirectoryURL(forCode: safeCode) else {
            return .failure(NSError(domain: "PackageStore", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的脚本编号: \(code)"]))
        }
        let bundleURL = pkgDir.appendingPathComponent("bundle.iaenc")
        ioLock.lock()
        let encData = try? Data(contentsOf: bundleURL)
        ioLock.unlock()
        guard let encData = encData,
              let decoded = Self.decryptBundleIAENC(data: encData, code: safeCode) else {
            return .failure(NSError(domain: "PackageStore", code: 404, userInfo: [NSLocalizedDescriptionKey: "无法读取或解密脚本包 #\(safeCode)"]))
        }

        var finalCfg = loadMergedUserConfig(forCode: safeCode)
        if let over = overrideUIConfig {
            for (k, v) in over where !(v is NSNull) {
                finalCfg[k] = v
            }
        }

        let pkgName = packagesSnapshot().first(where: { $0.code == safeCode })?.name ?? "脚本#\(safeCode)"
        let execCtx = JSExecutionPackageContext(
            packageCode: safeCode,
            packageDirURL: pkgDir,
            entryModule: decoded.main,
            inMemoryModules: decoded.modules,
            uiConfig: finalCfg
        )
        guard let entryCode = decoded.modules[decoded.main] ?? execCtx.resolveModuleCode(decoded.main) else {
            return .failure(NSError(domain: "PackageStore", code: 422, userInfo: [NSLocalizedDescriptionKey: "脚本包 #\(safeCode) 未找到入口模块 \(decoded.main)"]))
        }
        return .success((entrySource: entryCode, displayName: "#\(safeCode) \(pkgName)", context: execCtx))
    }

    // MARK: - 首次安装内置加密演示包 (#1000)，零明文落盘展示动态 UI 参数表单与多模块执行

    private func seedBuiltinEncryptedDemoPackage() {
        let demoUI: [String: Any] = [
            "title": "TikTok 智能养号任务配置",
            "subtitle": "所有源码已加密封装，仅展示可视化业务参数（可在电脑 VS Code 打包新编号上传服务器）",
            "items": [
                ["type": "select", "key": "country", "label": "目标代理国家", "options": ["US", "GB", "JP", "DE", "SG"], "default": "US"],
                ["type": "number", "key": "watchCount", "label": "刷视频总条数", "default": 20, "min": 1, "max": 500],
                ["type": "number", "key": "likeProb", "label": "随机点赞概率 (0~1)", "default": 0.15],
                ["type": "switch", "key": "requireVpn", "label": "启动前强制检测并开启 VPN", "default": true],
                ["type": "switch", "key": "openTikTok", "label": "自检后自动拉起 TikTok", "default": false],
                ["type": "text", "key": "searchKeyword", "label": "搜索垂类关键词", "default": "fitness", "placeholder": "留空则直接刷 For You 推荐流"],
                ["type": "textarea", "key": "commentSpintax", "label": "随机评论 Spintax 话术", "default": "{Awesome|Great|Nice} {video|post}! {🔥|❤️|👏}"]
            ]
        ]

        let modules: [String: String] = [
            "src/main.js": """
            const { checkEnvironment } = require("./utils/env");
            const { runWarmupLoop } = require("./tasks/warmup");

            const cfg = ui.getConfig();
            toast("已启动 #1000 养号包 · 机型 " + getDeviceModel());
            log("=== [Package #1000] UI Config ===", JSON.stringify(cfg));

            if (checkEnvironment(cfg)) {
              runWarmupLoop(cfg);
            }
            """,
            "src/utils/env.js": """
            exports.checkEnvironment = function (cfg) {
              keepAlive({ audio: true, location: true });
              log("[Env] 手机型号:", getDeviceModel(), "| 剩余存储:", device.freeDiskMB(), "MB");
              log("[Env] 当前前台包名:", currentApp(), "| VPN已连接:", isVpnActive());
              if (cfg.requireVpn && !isVpnActive()) {
                log("[Env] 检测到 VPN 未开启，正在尝试自动连接 VPN...");
                vpnOn();
              }
              return true;
            };
            """,
            "src/tasks/warmup.js": """
            exports.runWarmupLoop = function (cfg) {
              tiktok.autoGuard();
              if (!cfg.openTikTok) {
                toast("环境与多线程自检完成（未勾选拉起 TikTok）");
                const worker = threads.start(function () {
                  threads.setShared("subThreadPing", "OK @" + Date.now());
                });
                if (worker) worker.join(2000);
                log("[Threads] 子线程通信回传:", threads.getShared("subThreadPing"));
                return;
              }
              ensureCountry(cfg.country || "US");
              startApp("tiktok", 3500);
              const total = Math.max(1, Number(cfg.watchCount ?? 10));
              for (let i = 1; i <= total && !isStopped(); i++) {
                toast("正在浏览第 " + i + "/" + total + " 条视频");
                tiktok.watch(6, 13);
                if (chance(Number(cfg.likeProb ?? 0.15))) tiktok.like();
                tiktok.next();
                if (!waitPageChange(30000)) {
                  toast("页面 30 秒无变化，自动重启 TikTok 恢复！");
                  restartApp("tiktok", 3500);
                }
              }
              toast("养号任务全部完成！");
            };
            """
        ]

        _ = installPushedPackage(payload: [
            "code": "1000",
            "manifest": [
                "code": "1000",
                "name": "TikTok 智能养号模板 (内置演示)",
                "version": "0.5.0",
                "description": "多 JS 模块加密封装演示：包含 VPN 检测、机型识别、防卡死检测与多线程验证",
                "main": "src/main.js"
            ],
            "ui": demoUI,
            "modules": modules
        ])
    }
}
