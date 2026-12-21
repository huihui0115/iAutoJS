//
//  VisionEngine.swift
//  iAutoJS v0.4.0 混合视觉高速引擎：
//  1. 纯 Accelerate (vDSP SIMD) 零体积毫秒级跨分辨率 + Alpha 遮罩两级金字塔找小图 (Template Matching)
//  2. Apple Vision 硬件加速 OCR（支持 fast/accurate 双档位与彩色字体二值化提取）
//  3. 局部裁剪零浪费 4 字节单点取色 & 多点找色
//  4. 90ms 动作感知截屏微缓存 + withSnapshot 作用域锁帧共享
//

import Accelerate
import CommonCrypto
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UIKit
import Vision

/// 单条 OCR 识别结果（坐标已换算为左上角原点的屏幕逻辑点 pt）
struct OCRResultItem: Codable {
    let text: String
    let confidence: Double
    let bounds: NodeRect

    func toDictionary() -> [String: Any] {
        [
            "text": text,
            "confidence": confidence,
            "bounds": bounds.toDictionary()
        ]
    }
}

/// 单条小图匹配结果（坐标已换算为屏幕逻辑点 pt）
struct ImageMatchItem: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let centerX: Double
    let centerY: Double
    let score: Double
    let scale: Double

    func toDictionary() -> [String: Any] {
        [
            "x": (x * 10.0).rounded() / 10.0,
            "y": (y * 10.0).rounded() / 10.0,
            "width": (width * 10.0).rounded() / 10.0,
            "height": (height * 10.0).rounded() / 10.0,
            "centerX": (centerX * 10.0).rounded() / 10.0,
            "centerY": (centerY * 10.0).rounded() / 10.0,
            "score": (score * 1000.0).rounded() / 1000.0,
            "scale": (scale * 100.0).rounded() / 100.0
        ]
    }
}

/// 标准化的 RGBA8888 局部或全屏像素快照（支持 originOffsetPx 裁剪零内存浪费）
final class ScreenPixelBuffer {
    let widthPx: Int
    let heightPx: Int
    let offsetXPx: Int
    let offsetYPx: Int
    let scale: Double
    private let pixels: [UInt8]

    private static let sharedSRGBColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    init?(cgImage: CGImage, scale: Double, offsetXPx: Int = 0, offsetYPx: Int = 0) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }

        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = Self.sharedSRGBColorSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = buf.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let baseAddr = rawPtr.baseAddress else { return false }
            guard let ctx = CGContext(
                data: baseAddr,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        self.widthPx = w
        self.heightPx = h
        self.offsetXPx = offsetXPx
        self.offsetYPx = offsetYPx
        self.scale = scale > 0 ? scale : 1.0
        self.pixels = buf
    }

    @inline(__always)
    func rgbAtLocalPixel(lx: Int, ly: Int) -> (Int, Int, Int)? {
        guard lx >= 0, ly >= 0, lx < widthPx, ly < heightPx else { return nil }
        let idx = (ly * widthPx + lx) * 4
        return (Int(pixels[idx]), Int(pixels[idx + 1]), Int(pixels[idx + 2]))
    }

    @inline(__always)
    func rgbAtGlobalPixel(px: Int, py: Int) -> (Int, Int, Int)? {
        rgbAtLocalPixel(lx: px - offsetXPx, ly: py - offsetYPx)
    }
}

// MARK: - Accelerate (vDSP SIMD) 零体积两级金字塔 + Alpha 水平游程遮罩找图内核

private struct TemplateRowSpan {
    let dy: Int
    let startX: Int
    let length: Int
    let flatOffset: Int
}

private struct TemplateColorSample {
    let dx: Int
    let dy: Int
    let r: Float
    let g: Float
    let b: Float
}

private final class PreparedTemplateFeature {
    let width: Int
    let height: Int
    let validCount: Int
    let isFullyOpaque: Bool
    let transparentRatio: Float
    let spans: [TemplateRowSpan]
    let zeroMeanValues: [Float]
    let meanLuma: Float
    let energy: Float
    let transparentOffsets: [(dx: Int, dy: Int)]
    let fgColorSamples: [TemplateColorSample]
    let hasChromaticColor: Bool

    init(
        width: Int,
        height: Int,
        validCount: Int,
        isFullyOpaque: Bool,
        transparentRatio: Float,
        spans: [TemplateRowSpan],
        zeroMeanValues: [Float],
        meanLuma: Float,
        energy: Float,
        transparentOffsets: [(dx: Int, dy: Int)],
        fgColorSamples: [TemplateColorSample],
        hasChromaticColor: Bool
    ) {
        self.width = width
        self.height = height
        self.validCount = validCount
        self.isFullyOpaque = isFullyOpaque
        self.transparentRatio = transparentRatio
        self.spans = spans
        self.zeroMeanValues = zeroMeanValues
        self.meanLuma = meanLuma
        self.energy = energy
        self.transparentOffsets = transparentOffsets
        self.fgColorSamples = fgColorSamples
        self.hasChromaticColor = hasChromaticColor
    }
}

private struct CachedTemplateBundle {
    let mtime: TimeInterval
    let cgImage: CGImage
    let explicitBaseScale: Double?
    var preparedBySize: [String: PreparedTemplateFeature]
}

private final class AccelerateTemplateMatcher {
    static let shared = AccelerateTemplateMatcher()

    private let cacheLock = NSLock()
    private var bundleCache: [String: CachedTemplateBundle] = [:]
    private var cacheOrder: [String] = []
    private let maxCachedTemplates = 24

    func clearCache() {
        cacheLock.lock()
        bundleCache.removeAll()
        cacheOrder.removeAll()
        cacheLock.unlock()
    }

    private static func sha256Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                CC_SHA256(base, CC_LONG(data.count), &digest)
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 解析模板文件（支持 data:image base64、Documents/data/、Documents/data/templates/、Documents/scripts/）
    private func loadTemplateBundle(templateRef: String) -> (key: String, bundle: CachedTemplateBundle)? {
        let trimmed = templateRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. 支持内联 Base64 模板图（使用完整字节 SHA256 去重，彻底杜绝相同 PNG 头部导致的撞图串图）
        if trimmed.hasPrefix("data:image/") || trimmed.count > 260 {
            let rawB64: String
            if let comma = trimmed.firstIndex(of: ",") {
                rawB64 = String(trimmed[trimmed.index(after: comma)...])
            } else {
                rawB64 = trimmed
            }
            if let data = Data(base64Encoded: rawB64, options: .ignoreUnknownCharacters),
               let img = UIImage(data: data),
               let cg = img.cgImage {
                let key = "b64_\(Self.sha256Hex(data))"
                cacheLock.lock()
                if let hit = bundleCache[key] {
                    cacheLock.unlock()
                    return (key, hit)
                }
                let bundle = CachedTemplateBundle(mtime: 0, cgImage: cg, explicitBaseScale: nil, preparedBySize: [:])
                storeBundleLocked(key: key, bundle: bundle)
                cacheLock.unlock()
                return (key, bundle)
            }
        }

        // 2. 在沙盒候选目录中定位模板 PNG/JPG
        guard let resolvedURL = Self.resolveTemplateFileURL(trimmed) else {
            return nil
        }
        let pathKey = resolvedURL.path
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: pathKey)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0

        cacheLock.lock()
        if let existing = bundleCache[pathKey], existing.mtime == mtime {
            cacheLock.unlock()
            return (pathKey, existing)
        }
        cacheLock.unlock()

        guard let data = try? Data(contentsOf: resolvedURL),
              let uiImg = UIImage(data: data),
              let cg = uiImg.cgImage else {
            return nil
        }

        let lowerName = resolvedURL.deletingPathExtension().lastPathComponent.lowercased()
        let explicitScale: Double?
        if lowerName.hasSuffix("@3x") {
            explicitScale = 3.0
        } else if lowerName.hasSuffix("@2x") {
            explicitScale = 2.0
        } else if lowerName.hasSuffix("@1x") {
            explicitScale = 1.0
        } else {
            explicitScale = nil
        }

        let created = CachedTemplateBundle(
            mtime: mtime,
            cgImage: cg,
            explicitBaseScale: explicitScale,
            preparedBySize: [:]
        )
        cacheLock.lock()
        storeBundleLocked(key: pathKey, bundle: created)
        cacheLock.unlock()
        return (pathKey, created)
    }

    private func storeBundleLocked(key: String, bundle: CachedTemplateBundle) {
        if bundleCache[key] == nil {
            cacheOrder.append(key)
        }
        bundleCache[key] = bundle
        if cacheOrder.count > maxCachedTemplates {
            let evictCount = cacheOrder.count - maxCachedTemplates
            for i in 0..<evictCount {
                bundleCache.removeValue(forKey: cacheOrder[i])
            }
            cacheOrder.removeFirst(evictCount)
        }
    }

    static func resolveTemplateFileURL(_ rawPath: String) -> URL? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dataRoot = docs.appendingPathComponent("data", isDirectory: true)
        let tplRoot = dataRoot.appendingPathComponent("templates", isDirectory: true)
        let scriptsRoot = docs.appendingPathComponent("scripts", isDirectory: true)

        let clean = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return nil }

        let hasExt = !(URL(fileURLWithPath: clean).pathExtension.isEmpty)
        let names = hasExt ? [clean] : [clean, "\(clean).png", "\(clean)@2x.png", "\(clean)@3x.png"]

        var pkgRoots: [URL] = []
        if let pkgImgDir = VisionEngine.currentEffectivePackageImagesDirectory {
            // 支持已安装加密包 (Documents/packages/<code>/images) 与 VS Code 局域网直发调试工程 (Library/Caches/iauto_dev_debug/images)
            pkgRoots.append(pkgImgDir)
            pkgRoots.append(pkgImgDir.deletingLastPathComponent())
        }
        // 仅开放公共数据与模板目录，绝不将整个 Documents 根目录暴露，防止跨包探测已安装商业加密包的小图
        let publicRoots = [dataRoot, tplRoot, scriptsRoot]
        let roots = pkgRoots + publicRoots
        let hasActivePackage = !pkgRoots.isEmpty

        for (rootIdx, root) in roots.enumerated() {
            let rootStd = root.standardizedFileURL.path
            let rootPrefix = rootStd.hasSuffix("/") ? rootStd : (rootStd + "/")
            for candidate in names {
                let target = root.appendingPathComponent(candidate).standardizedFileURL
                if target.path.hasPrefix(rootPrefix) && fm.fileExists(atPath: target.path) {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue {
                        if hasActivePackage && rootIdx >= pkgRoots.count {
                            VisionEngine.warnFallbackTemplateOnce(rawName: clean)
                        }
                        return target
                    }
                }
            }
        }
        return nil
    }

    /// 使用 CGContext 硬件缩放图像为单通道亮度平面 [Float] (0~255)、Alpha [UInt8] 及反预乘 RGB 平面
    private static func rasterizeLumaPlane(
        cgImage: CGImage,
        targetW: Int,
        targetH: Int,
        needAlpha: Bool
    ) -> (luma: [Float], alpha: [UInt8], rgb: [Float])? {
        guard targetW >= 2, targetH >= 2 else { return nil }
        let count = targetW * targetH
        let bytesPerRow = targetW * 4
        var rgba = [UInt8](repeating: 0, count: count * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drawn = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: targetW,
                      height: targetH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: cs,
                      bitmapInfo: bmpInfo
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        guard drawn else { return nil }

        var luma = [Float](repeating: 0, count: count)
        var alpha = needAlpha ? [UInt8](repeating: 255, count: count) : []
        var rgbOut = needAlpha ? [Float](repeating: 0, count: count * 3) : []

        rgba.withUnsafeBufferPointer { src in
            luma.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                var idx4 = 0
                if needAlpha {
                    var idx3 = 0
                    for i in 0..<count {
                        let a = sBase[idx4 + 3]
                        alpha[i] = a
                        if a > 0 {
                            // 还原预乘亮度分量并做 255 顶值钳位，杜绝半透明边缘反预乘溢出
                            let invA = 255.0 / Float(a)
                            let r = min(255.0, Float(sBase[idx4]) * invA)
                            let g = min(255.0, Float(sBase[idx4 + 1]) * invA)
                            let b = min(255.0, Float(sBase[idx4 + 2]) * invA)
                            dBase[i] = 0.299 * r + 0.587 * g + 0.114 * b
                            rgbOut[idx3] = r
                            rgbOut[idx3 + 1] = g
                            rgbOut[idx3 + 2] = b
                        } else {
                            dBase[i] = 0
                        }
                        idx4 += 4
                        idx3 += 3
                    }
                } else {
                    for i in 0..<count {
                        let r = Float(sBase[idx4])
                        let g = Float(sBase[idx4 + 1])
                        let b = Float(sBase[idx4 + 2])
                        dBase[i] = 0.299 * r + 0.587 * g + 0.114 * b
                        idx4 += 4
                    }
                }
            }
        }
        return (luma, alpha, rgbOut)
    }

    private func prepareTemplateFeature(
        cacheKey: String,
        cgImage: CGImage,
        targetW: Int,
        targetH: Int
    ) -> PreparedTemplateFeature? {
        let sizeKey = "\(targetW)x\(targetH)"
        cacheLock.lock()
        if let hit = bundleCache[cacheKey]?.preparedBySize[sizeKey] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        guard let (luma, alpha, rgb) = Self.rasterizeLumaPlane(
            cgImage: cgImage,
            targetW: targetW,
            targetH: targetH,
            needAlpha: true
        ) else { return nil }

        // 自适应 Alpha 阈值：优先 >=145，细线条半透明图标自动放宽至 >=48，绝不将 alpha==0 的透明背景混入有效掩码
        func extractSpans(minAlpha: UInt8) -> ([TemplateRowSpan], [Float], [(Int, Int)]) {
            var outSpans: [TemplateRowSpan] = []
            var outVals: [Float] = []
            var fgCoords: [(Int, Int)] = []
            outVals.reserveCapacity(targetW * targetH)
            for y in 0..<targetH {
                let rowBase = y * targetW
                var x = 0
                while x < targetW {
                    while x < targetW && alpha[rowBase + x] < minAlpha {
                        x += 1
                    }
                    guard x < targetW else { break }
                    let startX = x
                    let flatOff = outVals.count
                    while x < targetW && alpha[rowBase + x] >= minAlpha {
                        outVals.append(luma[rowBase + x])
                        fgCoords.append((x, y))
                        x += 1
                    }
                    outSpans.append(TemplateRowSpan(
                        dy: y,
                        startX: startX,
                        length: x - startX,
                        flatOffset: flatOff
                    ))
                }
            }
            return (outSpans, outVals, fgCoords)
        }

        var (spans, validValues, fgCoords) = extractSpans(minAlpha: 145)
        if validValues.count < 8 {
            (spans, validValues, fgCoords) = extractSpans(minAlpha: 48)
        }
        if validValues.count < 4 {
            (spans, validValues, fgCoords) = extractSpans(minAlpha: 8)
        }
        let opaqueCount = validValues.count
        guard opaqueCount >= 4 else { return nil }

        let totalPixels = targetW * targetH
        var rawTransparentCoords: [(Int, Int)] = []
        for y in 0..<targetH {
            let rowBase = y * targetW
            for x in 0..<targetW where alpha[rowBase + x] <= 36 {
                rawTransparentCoords.append((x, y))
            }
        }
        // 均匀抽样最多 36 个透明背景锚点，用于纯白/纯色镂空图标与同色背景的对比度鉴别
        var transparentOffsets: [(dx: Int, dy: Int)] = []
        if !rawTransparentCoords.isEmpty {
            let strideStep = max(1, rawTransparentCoords.count / 36)
            var idx = 0
            while idx < rawTransparentCoords.count && transparentOffsets.count < 36 {
                let pt = rawTransparentCoords[idx]
                transparentOffsets.append((dx: pt.0, dy: pt.1))
                idx += strideStep
            }
        }

        // 均匀抽样最多 24 个高不透明前景像素 RGB，用于候选点色度二次验证（区分红心与灰白心）
        var fgColorSamples: [TemplateColorSample] = []
        var chromaticHits = 0
        if !fgCoords.isEmpty {
            let fgStep = max(1, fgCoords.count / 24)
            var idx = 0
            while idx < fgCoords.count && fgColorSamples.count < 24 {
                let (fx, fy) = fgCoords[idx]
                let pIdx = fy * targetW + fx
                let r = rgb[pIdx * 3]
                let g = rgb[pIdx * 3 + 1]
                let b = rgb[pIdx * 3 + 2]
                let sat = max(r, max(g, b)) - min(r, min(g, b))
                if sat >= 28.0 {
                    chromaticHits += 1
                }
                fgColorSamples.append(TemplateColorSample(dx: fx, dy: fy, r: r, g: g, b: b))
                idx += fgStep
            }
        }
        let hasChromaticColor = chromaticHits >= 3

        let isFullyOpaque = (opaqueCount == totalPixels)
        let transparentRatio = 1.0 - (Float(opaqueCount) / Float(max(1, totalPixels)))
        var sumT: Float = 0
        vDSP_sve(validValues, 1, &sumT, vDSP_Length(opaqueCount))
        let meanT = sumT / Float(opaqueCount)

        var zeroMean = [Float](repeating: 0, count: opaqueCount)
        for i in 0..<opaqueCount {
            zeroMean[i] = validValues[i] - meanT
        }
        var energyT: Float = 0
        vDSP_svesq(zeroMean, 1, &energyT, vDSP_Length(opaqueCount))

        let feat = PreparedTemplateFeature(
            width: targetW,
            height: targetH,
            validCount: opaqueCount,
            isFullyOpaque: isFullyOpaque,
            transparentRatio: transparentRatio,
            spans: spans,
            zeroMeanValues: zeroMean,
            meanLuma: meanT,
            energy: energyT,
            transparentOffsets: transparentOffsets,
            fgColorSamples: fgColorSamples,
            hasChromaticColor: hasChromaticColor
        )

        cacheLock.lock()
        bundleCache[cacheKey]?.preparedBySize[sizeKey] = feat
        cacheLock.unlock()
        return feat
    }

    /// 计算单个候选位置 (ox, oy) 的 Masked ZNCC + 透明轮廓对比度相似度分数 (0.0 ~ 1.0)
    @inline(__always)
    private static func scoreAtPosition(
        screenLuma: UnsafePointer<Float>,
        screenWidth: Int,
        ox: Int,
        oy: Int,
        feature: PreparedTemplateFeature
    ) -> Float {
        var dot: Float = 0
        var sumS: Float = 0
        var sumS2: Float = 0
        let countF = Float(feature.validCount)

        feature.zeroMeanValues.withUnsafeBufferPointer { tplBuf in
            guard let tBase = tplBuf.baseAddress else { return }
            for span in feature.spans {
                let sPtr = screenLuma.advanced(by: (oy + span.dy) * screenWidth + ox + span.startX)
                let tPtr = tBase.advanced(by: span.flatOffset)
                let n = vDSP_Length(span.length)

                var partDot: Float = 0
                var partSum: Float = 0
                var partSq: Float = 0
                vDSP_dotpr(sPtr, 1, tPtr, 1, &partDot, n)
                vDSP_sve(sPtr, 1, &partSum, n)
                vDSP_svesq(sPtr, 1, &partSq, n)

                dot += partDot
                sumS += partSum
                sumS2 += partSq
            }
        }

        let meanS = sumS / countF
        // 纯色/纯白镂空图标（如 TikTok 白色心形/分享/加号 PNG，前景方差极小 energy < 1.0）：
        // 必须同时校验透明背景锚点存在显著明暗反差，彻底杜绝纯白图标在纯白网页/底色上 (0,0) 误打 1.0 满分！
        if feature.energy < 1.0 {
            let fgDiff = abs(meanS - feature.meanLuma)
            if fgDiff > 56.0 {
                return 0.0
            }
            if !feature.transparentOffsets.isEmpty {
                var bgSum: Float = 0
                for pt in feature.transparentOffsets {
                    bgSum += screenLuma[(oy + pt.dy) * screenWidth + ox + pt.dx]
                }
                let bgMean = bgSum / Float(feature.transparentOffsets.count)
                let contrast = abs(meanS - bgMean)
                if contrast < 22.0 {
                    return 0.0
                }
                let baseScore = max(0.0, 1.0 - fgDiff / 96.0)
                let contrastFactor = min(1.0, (contrast - 14.0) / 36.0)
                return baseScore * contrastFactor
            }
            return max(0.0, 1.0 - fgDiff / 96.0)
        }

        let varS = max(0.0, sumS2 - (sumS * sumS) / countF)
        if varS < 1.0 {
            return 0.0
        }
        let denom = sqrtf(varS * feature.energy)
        guard denom > 1e-5 else { return 0.0 }
        var zncc = dot / denom
        // 拒绝明暗反转或均值差距过大 (>95 灰阶) 的伪纹理误匹配
        if zncc <= 0 || abs(meanS - feature.meanLuma) > 95.0 {
            return 0.0
        }
        // 若模板带透明镂空背景且前景本身近似单色，校验背景反差防止贴在纯同色块边缘虚高
        if !feature.transparentOffsets.isEmpty && (feature.energy / countF) < 64.0 {
            var bgSum: Float = 0
            for pt in feature.transparentOffsets {
                bgSum += screenLuma[(oy + pt.dy) * screenWidth + ox + pt.dx]
            }
            let bgMean = bgSum / Float(feature.transparentOffsets.count)
            if abs(meanS - bgMean) < 12.0 {
                zncc *= 0.65
            }
        }
        return min(1.0, zncc)
    }

    /// 对通过亮度 ZNCC 筛选的候选框执行极轻量局部 RGB 色度校验（精准区分已点赞红心与未点赞同亮度灰白心）
    private static func verifyCandidateColorScore(
        rawScore: Float,
        screenCG: CGImage,
        mapperScale: Double,
        globalXPt: Double,
        globalYPt: Double,
        feature: PreparedTemplateFeature
    ) -> Float {
        guard !feature.fgColorSamples.isEmpty else { return rawScore }
        let cropPx = CGRect(
            x: (globalXPt * mapperScale).rounded(.down),
            y: (globalYPt * mapperScale).rounded(.down),
            width: max(2.0, (Double(feature.width) * mapperScale).rounded(.up)),
            height: max(2.0, (Double(feature.height) * mapperScale).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: screenCG.width, height: screenCG.height))
        guard cropPx.width >= 2, cropPx.height >= 2,
              let subCG = screenCG.cropping(to: cropPx),
              let pixBuf = ScreenPixelBuffer(cgImage: subCG, scale: mapperScale) else {
            return rawScore
        }

        var totalRGBDiff: Float = 0
        var totalChromaDiff: Float = 0
        var checked = 0
        for sample in feature.fgColorSamples {
            let lx = min(pixBuf.widthPx - 1, max(0, Int(((Double(sample.dx) + 0.5) * mapperScale).rounded(.down))))
            let ly = min(pixBuf.heightPx - 1, max(0, Int(((Double(sample.dy) + 0.5) * mapperScale).rounded(.down))))
            guard let (sr, sg, sb) = pixBuf.rgbAtLocalPixel(lx: lx, ly: ly) else { continue }
            let rf = Float(sr), gf = Float(sg), bf = Float(sb)
            let dr = abs(rf - sample.r)
            let dg = abs(gf - sample.g)
            let db = abs(bf - sample.b)
            totalRGBDiff += (dr + dg + db) / 3.0
            // 比较红-青 / 绿-洋红 相对色差（不受屏幕整体亮度微变影响，专杀红心 vs 灰心）
            let tplRG = sample.r - sample.g
            let tplRB = sample.r - sample.b
            let scrRG = rf - gf
            let scrRB = rf - bf
            totalChromaDiff += (abs(tplRG - scrRG) + abs(tplRB - scrRB)) * 0.5
            checked += 1
        }
        guard checked > 0 else { return rawScore }
        let avgRGBDiff = totalRGBDiff / Float(checked)
        let avgChromaDiff = totalChromaDiff / Float(checked)

        if feature.hasChromaticColor && avgChromaDiff > 52.0 {
            let penalty = min(0.45, (avgChromaDiff - 36.0) / 160.0)
            return max(0.0, rawScore - penalty)
        }
        if !feature.hasChromaticColor && avgChromaDiff > 60.0 {
            // 模板是黑白灰图标，但屏幕候选区是高饱和彩色图标（如灰心模板扫到红心）
            let penalty = min(0.40, (avgChromaDiff - 42.0) / 160.0)
            return max(0.0, rawScore - penalty)
        }
        if avgRGBDiff > 85.0 {
            let penalty = min(0.30, (avgRGBDiff - 70.0) / 220.0)
            return max(0.0, rawScore - penalty)
        }
        return rawScore
    }

    /// 执行两级金字塔 (0.5x pt 粗搜 + 1.0x pt 精搜) 多尺度模板匹配
    func matchTemplate(
        screenCG: CGImage,
        mapper: CoordinateMapper,
        templateRef: String,
        regionPt: NodeRect?,
        threshold: Double,
        maxResults: Int,
        explicitTemplateScale: Double?,
        enableMultiScale: Bool
    ) -> [ImageMatchItem] {
        guard let (cacheKey, bundle) = loadTemplateBundle(templateRef: templateRef) else {
            LogStore.shared.warn("找图未找到模板文件: \(templateRef)")
            return []
        }

        // 确定屏幕搜索 ROI：若显式指定了 regionPt 但区域为空或完全在屏幕外，立即返回空数组（严禁静默退化为全屏）
        let fullW1x = max(4, Int(mapper.screenWidthPt.rounded()))
        let fullH1x = max(4, Int(mapper.screenHeightPt.rounded()))
        let fullHalfW = max(2, fullW1x / 2)
        let fullHalfH = max(2, fullH1x / 2)

        guard let fullPlanes = VisionEngine.readOrBuildFullScreenPyramid(
            for: screenCG,
            sw1x: fullW1x,
            sh1x: fullH1x,
            swHalf: fullHalfW,
            shHalf: fullHalfH,
            rasterizer: { cg, w, h in Self.rasterizeLumaPlane(cgImage: cg, targetW: w, targetH: h, needAlpha: false)?.luma }
        ) else { return [] }

        var roiOriginX = 0
        var roiOriginY = 0
        var sw1x = fullW1x
        var sh1x = fullH1x
        let screen1x: [Float]
        let screenHalf: [Float]?

        if let reg = regionPt {
            guard !reg.isEmpty else { return [] }
            let x0 = max(0, Int(reg.x.rounded(.down)))
            let y0 = max(0, Int(reg.y.rounded(.down)))
            let x1 = min(fullW1x, Int((reg.x + reg.width).rounded(.up)))
            let y1 = min(fullH1x, Int((reg.y + reg.height).rounded(.up)))
            let subW = x1 - x0
            let subH = y1 - y0
            guard subW >= 4, subH >= 4 else { return [] }

            if x0 == 0 && y0 == 0 && subW == fullW1x && subH == fullH1x {
                screen1x = fullPlanes.luma1x
                screenHalf = fullPlanes.lumaHalf
            } else {
                // 直接从同帧缓存的全屏 1x 亮度平面按行零损耗切片，彻底免去二次 CGContext 解码光栅化开销
                roiOriginX = x0
                roiOriginY = y0
                sw1x = subW
                sh1x = subH
                var subLuma = [Float](repeating: 0, count: subW * subH)
                fullPlanes.luma1x.withUnsafeBufferPointer { srcPtr in
                    subLuma.withUnsafeMutableBufferPointer { dstPtr in
                        guard let sBase = srcPtr.baseAddress, let dBase = dstPtr.baseAddress else { return }
                        for row in 0..<subH {
                            let srcRow = sBase.advanced(by: (y0 + row) * fullW1x + x0)
                            let dstRow = dBase.advanced(by: row * subW)
                            dstRow.update(from: srcRow, count: subW)
                        }
                    }
                }
                screen1x = subLuma
                // 局部 ROI 面积已经很小，直接在 1x 平面精搜既快又准，或者超过 80x80 时快速生成 2x2 均值半采样
                let swH = subW / 2
                let shH = subH / 2
                if swH >= 24 && shH >= 24 {
                    var halfBuf = [Float](repeating: 0, count: swH * shH)
                    for hy in 0..<shH {
                        let r0 = (hy * 2) * subW
                        let r1 = r0 + subW
                        let hRow = hy * swH
                        for hx in 0..<swH {
                            let c0 = hx * 2
                            halfBuf[hRow + hx] = 0.25 * (subLuma[r0 + c0] + subLuma[r0 + c0 + 1] + subLuma[r1 + c0] + subLuma[r1 + c0 + 1])
                        }
                    }
                    screenHalf = halfBuf
                } else {
                    screenHalf = nil
                }
            }
        } else {
            screen1x = fullPlanes.luma1x
            screenHalf = fullPlanes.lumaHalf
        }
        let swHalf = max(2, sw1x / 2)
        let shHalf = max(2, sh1x / 2)
        let roiMinXPt = Double(roiOriginX)
        let roiMinYPt = Double(roiOriginY)

        // 基准倍率：显式参数 > 文件名 @2x/@3x > 当前屏幕 scale
        let baseTplScale = explicitTemplateScale ?? bundle.explicitBaseScale ?? mapper.scale
        let baseW1x = Double(bundle.cgImage.width) / max(1.0, baseTplScale)
        let baseH1x = Double(bundle.cgImage.height) / max(1.0, baseTplScale)

        // 构建尺度列表：若未标注 @2x/@3x 且开启自适应多尺度，自动覆盖 @3x->@2x (1.5) 与 @2x->@3x (0.667) 跨机比例
        var candidateScales: [Double] = [1.0]
        if enableMultiScale {
            candidateScales.append(contentsOf: [0.93, 1.07])
            if explicitTemplateScale == nil && bundle.explicitBaseScale == nil {
                candidateScales.append(contentsOf: [0.667, 1.5])
            }
        }

        let minScore = Float(min(max(threshold, 0.45), 0.99))
        var rawHits: [ImageMatchItem] = []

        for scaleFactor in candidateScales {
            let tw1x = Int((baseW1x * scaleFactor).rounded())
            let th1x = Int((baseH1x * scaleFactor).rounded())
            guard tw1x >= 4, th1x >= 4, tw1x <= sw1x, th1x <= sh1x else { continue }
            guard let feat1x = prepareTemplateFeature(
                cacheKey: cacheKey,
                cgImage: bundle.cgImage,
                targetW: tw1x,
                targetH: th1x
            ) else { continue }

            // 高透明镂空图标 (>30% 透明) 或纯白/纯色平坦图标跳过 0.5x 粗搜直走 1x，杜绝细线条在半采样下湮灭漏检
            let usePyramid = (tw1x >= 16 && th1x >= 16 && screenHalf != nil && feat1x.transparentRatio <= 0.30 && feat1x.energy >= 1.0)
            if usePyramid, let sHalf = screenHalf {
                let twHalf = max(4, tw1x / 2)
                let thHalf = max(4, th1x / 2)
                guard twHalf <= swHalf, thHalf <= shHalf,
                      let featHalf = prepareTemplateFeature(
                          cacheKey: cacheKey,
                          cgImage: bundle.cgImage,
                          targetW: twHalf,
                          targetH: thHalf
                      ) else { continue }

                let coarseLimitX = swHalf - twHalf
                let coarseLimitY = shHalf - thHalf
                let coarseFloor = max(0.45, minScore - 0.20)
                var coarsePeaks: [(x: Int, y: Int, s: Float)] = []

                sHalf.withUnsafeBufferPointer { sHalfPtr in
                    guard let basePtr = sHalfPtr.baseAddress else { return }
                    for cy in 0...coarseLimitY {
                        for cx in 0...coarseLimitX {
                            let sc = Self.scoreAtPosition(
                                screenLuma: basePtr,
                                screenWidth: swHalf,
                                ox: cx,
                                oy: cy,
                                feature: featHalf
                            )
                            if sc >= coarseFloor {
                                coarsePeaks.append((cx, cy, sc))
                            }
                        }
                    }
                }

                // 粗搜层局部抑制挑出 Top-K 种子点进入 1x 精搜
                coarsePeaks.sort { $0.s > $1.s }
                let nmsDist = max(3, min(twHalf, thHalf) / 3)
                var seeds: [(x: Int, y: Int, s: Float)] = []
                let maxSeeds = max(12, maxResults * 4)
                for p in coarsePeaks {
                    let tooClose = seeds.contains { abs($0.x - p.x) < nmsDist && abs($0.y - p.y) < nmsDist }
                    if !tooClose {
                        seeds.append(p)
                        if seeds.count >= maxSeeds { break }
                    }
                }

                let fineLimitX = sw1x - tw1x
                let fineLimitY = sh1x - th1x
                screen1x.withUnsafeBufferPointer { s1xPtr in
                    guard let basePtr = s1xPtr.baseAddress else { return }
                    for seed in seeds {
                        let centerX = seed.x * 2
                        let centerY = seed.y * 2
                        let minFX = max(0, centerX - 3)
                        let maxFX = min(fineLimitX, centerX + 3)
                        let minFY = max(0, centerY - 3)
                        let maxFY = min(fineLimitY, centerY + 3)
                        guard minFX <= maxFX, minFY <= maxFY else { continue }

                        var bestS: Float = -1
                        var bestX = centerX
                        var bestY = centerY
                        for fy in minFY...maxFY {
                            for fx in minFX...maxFX {
                                let sc = Self.scoreAtPosition(
                                    screenLuma: basePtr,
                                    screenWidth: sw1x,
                                    ox: fx,
                                    oy: fy,
                                    feature: feat1x
                                )
                                if sc > bestS {
                                    bestS = sc
                                    bestX = fx
                                    bestY = fy
                                }
                            }
                        }
                        if bestS >= minScore {
                            let gx = roiMinXPt + Double(bestX)
                            let gy = roiMinYPt + Double(bestY)
                            let verifiedScore = Self.verifyCandidateColorScore(
                                rawScore: bestS,
                                screenCG: screenCG,
                                mapperScale: mapper.scale,
                                globalXPt: gx,
                                globalYPt: gy,
                                feature: feat1x
                            )
                            if verifiedScore >= minScore {
                                let wPt = Double(tw1x)
                                let hPt = Double(th1x)
                                rawHits.append(ImageMatchItem(
                                    x: gx,
                                    y: gy,
                                    width: wPt,
                                    height: hPt,
                                    centerX: gx + wPt * 0.5,
                                    centerY: gy + hPt * 0.5,
                                    score: Double(verifiedScore),
                                    scale: scaleFactor
                                ))
                            }
                        }
                    }
                }
            } else {
                // 小图标或透明镂空图标直接在 1x 逻辑平面精确扫描，局部 3x3 峰值提取后再做 RGB 色度校验
                let limitX = sw1x - tw1x
                let limitY = sh1x - th1x
                var candidates1x: [(fx: Int, fy: Int, sc: Float)] = []
                screen1x.withUnsafeBufferPointer { s1xPtr in
                    guard let basePtr = s1xPtr.baseAddress else { return }
                    for fy in 0...limitY {
                        for fx in 0...limitX {
                            let sc = Self.scoreAtPosition(
                                screenLuma: basePtr,
                                screenWidth: sw1x,
                                ox: fx,
                                oy: fy,
                                feature: feat1x
                            )
                            if sc >= minScore {
                                candidates1x.append((fx, fy, sc))
                            }
                        }
                    }
                }
                candidates1x.sort { $0.sc > $1.sc }
                let localNms = max(4, min(tw1x, th1x) / 3)
                var kept1x: [(fx: Int, fy: Int, sc: Float)] = []
                let cap1x = max(16, maxResults * 6)
                for cand in candidates1x {
                    let near = kept1x.contains { abs($0.fx - cand.fx) < localNms && abs($0.fy - cand.fy) < localNms }
                    if !near {
                        kept1x.append(cand)
                        if kept1x.count >= cap1x { break }
                    }
                }
                for cand in kept1x {
                    let gx = roiMinXPt + Double(cand.fx)
                    let gy = roiMinYPt + Double(cand.fy)
                    let verifiedScore = Self.verifyCandidateColorScore(
                        rawScore: cand.sc,
                        screenCG: screenCG,
                        mapperScale: mapper.scale,
                        globalXPt: gx,
                        globalYPt: gy,
                        feature: feat1x
                    )
                    if verifiedScore >= minScore {
                        let wPt = Double(tw1x)
                        let hPt = Double(th1x)
                        rawHits.append(ImageMatchItem(
                            x: gx,
                            y: gy,
                            width: wPt,
                            height: hPt,
                            centerX: gx + wPt * 0.5,
                            centerY: gy + hPt * 0.5,
                            score: Double(verifiedScore),
                            scale: scaleFactor
                        ))
                    }
                }
            }

            // 单目标查找若在主尺度 1.0 已取得高置信度命中，立即提前返回节省多尺度开销
            if maxResults == 1, scaleFactor == 1.0, rawHits.contains(where: { $0.score >= max(threshold, 0.88) }) {
                break
            }
        }

        // 全局非极大值抑制 (NMS) 去重并按置信度降序输出
        rawHits.sort { $0.score > $1.score }
        var finalResults: [ImageMatchItem] = []
        for item in rawHits {
            let overlapped = finalResults.contains { kept in
                abs(kept.centerX - item.centerX) < max(6.0, min(kept.width, item.width) * 0.45) &&
                abs(kept.centerY - item.centerY) < max(6.0, min(kept.height, item.height) * 0.45)
            }
            if !overlapped {
                finalResults.append(item)
                if finalResults.count >= max(1, maxResults) {
                    break
                }
            }
        }
        return finalResults
    }
}

// MARK: - 视觉识别、找图、截屏与图色引擎

private final class ThreadLockedScreenFrame: NSObject {
    var depthCount: Int = 0
    var cgImage: CGImage?
    var mapper: CoordinateMapper?

    func clearFrameKeepDepth() {
        cgImage = nil
        mapper = nil
    }
}

enum VisionEngine {
    private static let configLock = NSLock()
    private static let tlsScreenKey = "com.iautojs.tls.screenLockedFrame"
    private static let tlsPackageImgDirKey = "com.iautojs.tls.packageImagesDir"
    private static var _recognitionLanguages: [String] = ["en-US", "zh-Hans", "zh-Hant"]
    /// A9/A10 (2GB RAM) 老机型默认或可手动切为 fast 模式，OCR 提速 3~4 倍
    private static var _fastOCRMode: Bool = DeviceMetricsCache.shared.snapshot.isLowMemoryDevice
    private static var _activePackageImagesDir: URL?
    private static var _warnedFallbackTemplates: Set<String> = []

    static var activePackageImagesDirectory: URL? {
        get {
            configLock.lock()
            defer { configLock.unlock() }
            return _activePackageImagesDir
        }
        set {
            configLock.lock()
            _activePackageImagesDir = newValue
            _warnedFallbackTemplates.removeAll()
            configLock.unlock()
            AccelerateTemplateMatcher.shared.clearCache()
        }
    }

    static var currentEffectivePackageImagesDirectory: URL? {
        if let tlsURL = Thread.current.threadDictionary[tlsPackageImgDirKey] as? URL {
            return tlsURL
        }
        return activePackageImagesDirectory
    }

    static func bindCurrentThreadPackageImagesDirectory(_ dir: URL?) {
        if let dir = dir {
            Thread.current.threadDictionary[tlsPackageImgDirKey] = dir
        } else {
            Thread.current.threadDictionary.removeObject(forKey: tlsPackageImgDirKey)
        }
    }

    fileprivate static func warnFallbackTemplateOnce(rawName: String) {
        configLock.lock()
        let inserted = _warnedFallbackTemplates.insert(rawName).inserted
        configLock.unlock()
        if inserted {
            LogStore.shared.warn("提示: 小图 '\(rawName)' 当前命中了本机公共 templates/ 目录而非工程 images/ 目录；打包分发前请将其同步至工程 images/ 以防他机缺失。")
        }
    }

    private static var cachedScreenCG: CGImage?
    private static var cachedMapper: CoordinateMapper?
    private static var cachedScreenTime: TimeInterval = 0
    private static var cachedPyramidKey: String = ""
    private static var cachedFullLuma1x: [Float]?
    private static var cachedFullLumaHalf: [Float]?
    private static var cachedPixelBufferFrameId: ObjectIdentifier?
    private static var cachedPixelBuffer: ScreenPixelBuffer?
    private static var cachedPixelSampleHits: Int = 0
    private static let sharedSRGBColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let microScreenTTL: TimeInterval = 0.090
    private static var memoryHookRegistered: Bool = false

    private static func currentThreadScreenFrame(createIfMissing: Bool) -> ThreadLockedScreenFrame? {
        let dict = Thread.current.threadDictionary
        if let existing = dict[tlsScreenKey] as? ThreadLockedScreenFrame {
            return existing
        }
        guard createIfMissing else { return nil }
        let created = ThreadLockedScreenFrame()
        dict[tlsScreenKey] = created
        return created
    }

    fileprivate static func readOrBuildFullScreenPyramid(
        for screenCG: CGImage,
        sw1x: Int,
        sh1x: Int,
        swHalf: Int,
        shHalf: Int,
        rasterizer: (CGImage, Int, Int) -> [Float]?
    ) -> (luma1x: [Float], lumaHalf: [Float]?)? {
        let key = "\(ObjectIdentifier(screenCG).hashValue)_\(sw1x)x\(sh1x)"
        configLock.lock()
        if cachedScreenCG === screenCG, cachedPyramidKey == key, let l1 = cachedFullLuma1x {
            let lh = cachedFullLumaHalf
            configLock.unlock()
            return (l1, lh)
        }
        configLock.unlock()

        guard let built1x = rasterizer(screenCG, sw1x, sh1x) else { return nil }
        let builtHalf = (swHalf >= 8 && shHalf >= 8) ? rasterizer(screenCG, swHalf, shHalf) : nil

        configLock.lock()
        if cachedScreenCG === screenCG {
            cachedPyramidKey = key
            cachedFullLuma1x = built1x
            cachedFullLumaHalf = builtHalf
        }
        configLock.unlock()
        return (built1x, builtHalf)
    }

    private static func clearScreenFrameLocked() {
        cachedScreenCG = nil
        cachedMapper = nil
        cachedScreenTime = 0
        cachedPyramidKey = ""
        cachedFullLuma1x = nil
        cachedFullLumaHalf = nil
        cachedPixelBufferFrameId = nil
        cachedPixelBuffer = nil
        cachedPixelSampleHits = 0
    }

    private static func ensureMemoryHookRegistered() {
        configLock.lock()
        let already = memoryHookRegistered
        memoryHookRegistered = true
        configLock.unlock()
        if !already {
            MemoryAndDeviceMonitor.shared.registerCachePurgeHook {
                clearCaches()
            }
        }
    }

    static var recognitionLanguages: [String] {
        get {
            configLock.lock()
            defer { configLock.unlock() }
            return _recognitionLanguages
        }
        set {
            configLock.lock()
            _recognitionLanguages = newValue.isEmpty ? ["en-US"] : newValue
            configLock.unlock()
        }
    }

    static var isFastOCRMode: Bool {
        get {
            configLock.lock()
            defer { configLock.unlock() }
            return _fastOCRMode
        }
        set {
            configLock.lock()
            _fastOCRMode = newValue
            configLock.unlock()
        }
    }

    static func setOcrMode(_ mode: String) {
        let lower = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        isFastOCRMode = (lower == "fast" || lower == "speed")
    }

    // MARK: - withSnapshot 线程局部锁帧与 90ms 动作感知微缓存控制

    static func lockScreenSnapshot() {
        ensureMemoryHookRegistered()
        if let tls = currentThreadScreenFrame(createIfMissing: true) {
            tls.depthCount += 1
        }
    }

    static func unlockScreenSnapshot() {
        guard let tls = currentThreadScreenFrame(createIfMissing: false) else { return }
        if tls.depthCount <= 1 {
            tls.depthCount = 0
            tls.clearFrameKeepDepth()
            Thread.current.threadDictionary.removeObject(forKey: tlsScreenKey)
        } else {
            tls.depthCount -= 1
        }
    }

    static func resetAllScreenLocks() {
        Thread.current.threadDictionary.removeObject(forKey: tlsScreenKey)
        configLock.lock()
        clearScreenFrameLocked()
        configLock.unlock()
    }

    /// 任何点击/滑动/输入动作发生时立即丢弃当前线程锁帧快照与全局截屏微缓存
    static func invalidateLiveCachesOnAction() {
        if let tls = currentThreadScreenFrame(createIfMissing: false) {
            tls.clearFrameKeepDepth()
        }
        configLock.lock()
        clearScreenFrameLocked()
        configLock.unlock()
    }

    static func clearCaches() {
        configLock.lock()
        clearScreenFrameLocked()
        configLock.unlock()
        AccelerateTemplateMatcher.shared.clearCache()
    }

    /// 单条解析后的颜色条件（支持三通道独立偏色）
    struct ColorSpec {
        let rgb: (Int, Int, Int)
        let delta: (Int, Int, Int)?
    }

    /// 解析单色或 "|" 多色联合表达式，兼容 "#RRGGBB" / "#RGB" / "0xRRGGBB" / "rgb(r,g,b)" 及可选 "-DRDGDB" 偏色后缀
    static func parseColorSpecs(_ spec: String) -> [ColorSpec] {
        let rawList = spec.split(separator: "|", omittingEmptySubsequences: true)
        var results: [ColorSpec] = []
        results.reserveCapacity(rawList.count)

        func parseSingleColor(_ raw: String) -> (Int, Int, Int)? {
            var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let lower = clean.lowercased()
            if lower.hasPrefix("rgb(") && lower.hasSuffix(")") {
                let inner = clean.dropFirst(4).dropLast(1)
                let nums = inner.split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                guard nums.count == 3 else { return nil }
                return (
                    min(255, max(0, nums[0])),
                    min(255, max(0, nums[1])),
                    min(255, max(0, nums[2]))
                )
            }
            if clean.hasPrefix("#") {
                clean.removeFirst()
            } else if lower.hasPrefix("0x") {
                clean.removeFirst(2)
            }
            if clean.count == 3, let val = Int(clean, radix: 16) {
                let r = ((val >> 8) & 0xF) * 17
                let g = ((val >> 4) & 0xF) * 17
                let b = (val & 0xF) * 17
                return (r, g, b)
            }
            guard clean.count == 6, let val = Int(clean, radix: 16) else { return nil }
            return ((val >> 16) & 0xFF, (val >> 8) & 0xFF, val & 0xFF)
        }

        for item in rawList {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
            guard let firstPart = parts.first, let baseRGB = parseSingleColor(firstPart) else { continue }
            if parts.count == 2 {
                guard let deltaRGB = parseSingleColor(parts[1]) else { continue }
                results.append(ColorSpec(rgb: baseRGB, delta: deltaRGB))
            } else {
                results.append(ColorSpec(rgb: baseRGB, delta: nil))
            }
        }
        return results
    }

    /// 解析 "#RRGGBB" / "#RGB" / "0xRRGGBB" / "rgb(r,g,b)"（支持可选 "-#DRDGDB" 偏色后缀，主函数提取基准 RGB）
    static func parseHexColor(_ hex: String) -> (Int, Int, Int)? {
        parseColorSpecs(hex).first?.rgb
    }

    /// 解析首条颜色及可选三通道独立偏色 "#RRGGBB-#DRDGDB" / "0xRRGGBB-101010"
    static func parseHexColorSpec(_ spec: String) -> (rgb: (Int, Int, Int), delta: (Int, Int, Int)?)? {
        guard let first = parseColorSpecs(spec).first else { return nil }
        return (first.rgb, first.delta)
    }

    static func formatHexColor(r: Int, g: Int, b: Int) -> String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    @inline(__always)
    private static func colorMatches(
        _ c1: (Int, Int, Int),
        _ c2: (Int, Int, Int),
        tolerance: Int,
        explicitDelta: (Int, Int, Int)? = nil
    ) -> Bool {
        if let d = explicitDelta {
            return abs(c1.0 - c2.0) <= max(d.0, 0) &&
                   abs(c1.1 - c2.1) <= max(d.1, 0) &&
                   abs(c1.2 - c2.2) <= max(d.2, 0)
        }
        return abs(c1.0 - c2.0) <= tolerance &&
               abs(c1.1 - c2.1) <= tolerance &&
               abs(c1.2 - c2.2) <= tolerance
    }

    @inline(__always)
    private static func colorMatchesAny(
        _ actual: (Int, Int, Int),
        specs: [ColorSpec],
        tolerance: Int
    ) -> Bool {
        for spec in specs {
            if colorMatches(actual, spec.rgb, tolerance: tolerance, explicitDelta: spec.delta) {
                return true
            }
        }
        return false
    }

    /// 获取当前屏幕 CGImage 与缩放倍率（带 90ms 微缓存、withSnapshot 线程局部锁帧隔离与前台横竖屏自适应）
    static func captureScreenCGImage(bypassCache: Bool = false) -> (CGImage, CoordinateMapper)? {
        ensureMemoryHookRegistered()
        if !bypassCache {
            if let tls = currentThreadScreenFrame(createIfMissing: false),
               tls.depthCount > 0,
               let lockedCG = tls.cgImage,
               let lockedMP = tls.mapper {
                return (lockedCG, lockedMP)
            }
            configLock.lock()
            if let cg = cachedScreenCG, let mp = cachedMapper {
                let age = ProcessInfo.processInfo.systemUptime - cachedScreenTime
                if age >= 0 && age <= microScreenTTL {
                    configLock.unlock()
                    if let tls = currentThreadScreenFrame(createIfMissing: false), tls.depthCount > 0 {
                        tls.cgImage = cg
                        tls.mapper = mp
                    }
                    return (cg, mp)
                }
            }
            configLock.unlock()
        }

        let mapper = CoordinateMapper.current()
        guard let uiImage = SelfRunnerBridge.captureScreenshotImage(),
              let cg = uiImage.cgImage else {
            return nil
        }

        var effWidthPt = mapper.screenWidthPt
        var effHeightPt = mapper.screenHeightPt
        let cgIsLandscape = cg.width > cg.height
        let mpIsLandscape = effWidthPt > effHeightPt
        if cgIsLandscape != mpIsLandscape && effWidthPt > 0 && effHeightPt > 0 {
            swap(&effWidthPt, &effHeightPt)
        }
        let realScale = effWidthPt > 0 ? (Double(cg.width) / effWidthPt) : mapper.scale
        let adjustedMapper = CoordinateMapper(
            screenWidthPt: effWidthPt,
            screenHeightPt: effHeightPt,
            scale: realScale > 0 ? realScale : mapper.scale
        )

        if !bypassCache, let tls = currentThreadScreenFrame(createIfMissing: false), tls.depthCount > 0 {
            tls.cgImage = cg
            tls.mapper = adjustedMapper
        }

        configLock.lock()
        cachedScreenCG = cg
        cachedMapper = adjustedMapper
        cachedScreenTime = ProcessInfo.processInfo.systemUptime
        cachedPyramidKey = ""
        cachedFullLuma1x = nil
        cachedFullLumaHalf = nil
        cachedPixelBufferFrameId = nil
        cachedPixelBuffer = nil
        cachedPixelSampleHits = 0
        configLock.unlock()

        return (cg, adjustedMapper)
    }

    // MARK: - 颜色滤镜二值化预处理（提取复杂视频背景上的指定颜色文字，支持多色 "|" 与 "-DRDGDB" 偏色）

    private static func binarizeCGImageByColor(_ cgImage: CGImage, specs: [ColorSpec], tolerance: Int) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 4, h >= 4, !specs.isEmpty else { return nil }
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 255, count: h * bytesPerRow)
        let cs = sharedSRGBColorSpace
        let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        return buf.withUnsafeMutableBytes { rawPtr -> CGImage? in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: cs,
                      bitmapInfo: bmpInfo
                  ) else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            let pxPtr = base.assumingMemoryBound(to: UInt8.self)
            let total = w * h
            let tol = max(5, min(140, tolerance))
            var idx = 0
            for _ in 0..<total {
                let r = Int(pxPtr[idx])
                let g = Int(pxPtr[idx + 1])
                let b = Int(pxPtr[idx + 2])
                let hit = colorMatchesAny((r, g, b), specs: specs, tolerance: tol)
                let outVal: UInt8 = hit ? 0 : 255 // 命中文字置纯黑，背景置纯白，最大化 Vision OCR 对比度
                pxPtr[idx] = outVal
                pxPtr[idx + 1] = outVal
                pxPtr[idx + 2] = outVal
                pxPtr[idx + 3] = 255
                idx += 4
            }
            return ctx.makeImage()
        }
    }

    // MARK: - Apple Vision OCR（支持 fast/accurate 模式与颜色提取二值化）

    static func recognizeText(
        regionPt: NodeRect? = nil,
        fastOverride: Bool? = nil,
        colorFilterHex: String? = nil,
        colorTolerance: Int = 38
    ) -> [OCRResultItem] {
        autoreleasepool {
        guard let (fullCG, mapper) = captureScreenCGImage() else {
            LogStore.shared.warn("OCR 截屏失败：驱动尚未激活或无法获取画面")
            return []
        }

        let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
        var targetCG = fullCG
        var basePt = NodeRect(x: 0, y: 0, width: mapper.screenWidthPt, height: mapper.screenHeightPt)

        if let region = regionPt {
            guard !region.isEmpty else { return [] }
            let cropPx = CGRect(
                x: region.x * mapper.scale,
                y: region.y * mapper.scale,
                width: region.width * mapper.scale,
                height: region.height * mapper.scale
            ).intersection(fullBoundsPx).integral

            guard cropPx.width >= 4, cropPx.height >= 4, let cropped = fullCG.cropping(to: cropPx) else {
                return []
            }
            targetCG = cropped
            basePt = NodeRect(
                x: Double(cropPx.minX) / mapper.scale,
                y: Double(cropPx.minY) / mapper.scale,
                width: Double(cropPx.width) / mapper.scale,
                height: Double(cropPx.height) / mapper.scale
            )
        }

        if let hex = colorFilterHex, !hex.isEmpty {
            let specs = parseColorSpecs(hex)
            if !specs.isEmpty,
               let binarized = binarizeCGImageByColor(targetCG, specs: specs, tolerance: colorTolerance) {
                targetCG = binarized
            }
        }

        var items: [OCRResultItem] = []
        let request = VNRecognizeTextRequest { req, err in
            if let err = err {
                LogStore.shared.warn("Vision OCR 异常: \(err.localizedDescription)")
                return
            }
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let str = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if str.isEmpty { continue }

                let box = obs.boundingBox
                let x = basePt.x + Double(box.minX) * basePt.width
                let y = basePt.y + (1.0 - Double(box.maxY)) * basePt.height
                let w = Double(box.width) * basePt.width
                let h = Double(box.height) * basePt.height

                items.append(OCRResultItem(
                    text: str,
                    confidence: Double(candidate.confidence),
                    bounds: NodeRect(x: x, y: y, width: w, height: h)
                ))
            }
        }

        let useFast = fastOverride ?? Self.isFastOCRMode
        request.recognitionLevel = useFast ? .fast : .accurate
        request.usesLanguageCorrection = !useFast
        request.recognitionLanguages = Self.recognitionLanguages

        let handler = VNImageRequestHandler(cgImage: targetCG, options: [:])
        do {
            try handler.perform([request])
        } catch {
            LogStore.shared.error("执行 VNImageRequestHandler 失败: \(error.localizedDescription)")
        }

        items.sort {
            if abs($0.bounds.centerY - $1.bounds.centerY) > 8.0 {
                return $0.bounds.centerY < $1.bounds.centerY
            }
            return $0.bounds.centerX < $1.bounds.centerX
        }
        return items
        } // autoreleasepool
    }

    // MARK: - Accelerate 毫秒级跨分辨率找图 (findImage / findAllImages)

    static func findImages(
        templatePath: String,
        regionPt: NodeRect? = nil,
        threshold: Double = 0.82,
        maxResults: Int = 1,
        templateScale: Double? = nil,
        multiScale: Bool = true
    ) -> [ImageMatchItem] {
        autoreleasepool {
        guard let (cg, mapper) = captureScreenCGImage() else {
            return []
        }
        return AccelerateTemplateMatcher.shared.matchTemplate(
            screenCG: cg,
            mapper: mapper,
            templateRef: templatePath,
            regionPt: regionPt,
            threshold: threshold,
            maxResults: maxResults,
            explicitTemplateScale: templateScale,
            enableMultiScale: multiScale
        )
        }
    }

    // MARK: - 截屏落盘与一键截取制作小图模板 (saveScreenshot)

    static func saveScreenshot(
        relativePath: String?,
        regionPt: NodeRect? = nil,
        quality: Double = 0.85
    ) -> [String: Any] {
        autoreleasepool {
        guard let (fullCG, mapper) = captureScreenCGImage(bypassCache: true) else {
            return ["ok": false, "error": "截屏失败：驱动尚未激活"]
        }

        var targetCG = fullCG
        var actualWidthPt = mapper.screenWidthPt
        var actualHeightPt = mapper.screenHeightPt

        if let region = regionPt {
            guard !region.isEmpty else {
                return ["ok": false, "error": "截图区域宽高必须大于 0"]
            }
            let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
            let cropPx = CGRect(
                x: (region.x * mapper.scale).rounded(),
                y: (region.y * mapper.scale).rounded(),
                width: (region.width * mapper.scale).rounded(),
                height: (region.height * mapper.scale).rounded()
            ).intersection(fullBoundsPx)
            guard cropPx.width >= 2, cropPx.height >= 2, let cropped = fullCG.cropping(to: cropPx) else {
                return ["ok": false, "error": "截图区域超出当前屏幕范围"]
            }
            targetCG = cropped
            actualWidthPt = Double(cropped.width) / mapper.scale
            actualHeightPt = Double(cropped.height) / mapper.scale
        }

        let rel: String
        let isAutoNumberedShot: Bool
        if let provided = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            rel = provided.replacingOccurrences(of: "\\", with: "/")
            isAutoNumberedShot = false
        } else {
            let ts = Int(Date().timeIntervalSince1970 * 1000)
            rel = "screenshots/shot_\(ts).jpg"
            isAutoNumberedShot = true
        }

        guard let destURL = JSFileSystemBridge.resolveSafeDataURL(rel),
              destURL != JSFileSystemBridge.dataRootURL else {
            return ["ok": false, "error": "禁止越界写入 data 目录之外的路径"]
        }
        try? FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let uiImg = UIImage(cgImage: targetCG, scale: CGFloat(mapper.scale), orientation: .up)
        let ext = destURL.pathExtension.lowercased()
        let encoded: Data?
        if ext == "png" {
            encoded = uiImg.pngData()
        } else {
            encoded = uiImg.jpegData(compressionQuality: CGFloat(min(max(quality, 0.1), 1.0)))
        }
        guard let imgData = encoded else {
            return ["ok": false, "error": "图像编码失败"]
        }
        do {
            try imgData.write(to: destURL, options: .atomic)
            if rel.contains("template") || ext == "png" {
                AccelerateTemplateMatcher.shared.clearCache()
            }
            // 自动轮转清理无参自动截图（保留最新 60 张，保护 16GB/32GB 苹果 7 7x24h 挂机不塞满存储）
            if isAutoNumberedShot {
                let shotsDir = destURL.deletingLastPathComponent()
                if let files = try? FileManager.default.contentsOfDirectory(atPath: shotsDir.path) {
                    let autoShots = files.filter { $0.hasPrefix("shot_") }.sorted()
                    if autoShots.count > 60 {
                        for oldName in autoShots.prefix(autoShots.count - 60) {
                            try? FileManager.default.removeItem(at: shotsDir.appendingPathComponent(oldName))
                        }
                    }
                }
            }
            return [
                "ok": true,
                "path": rel,
                "widthPt": (actualWidthPt * 10.0).rounded() / 10.0,
                "heightPt": (actualHeightPt * 10.0).rounded() / 10.0,
                "scale": mapper.scale,
                "bytes": imgData.count
            ]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        }
    }

    // MARK: - 同帧像素复用与高速图色/多点找色/聚类找全色

    /// 同帧像素读取器：单帧首次取色零全屏开销(4字节)；同帧 >=2 次取色自动晋升为全帧 ScreenPixelBuffer 复用（纳秒级下标访问）
    private static func readPixelRGB(cg: CGImage, mapper: CoordinateMapper, px: Int, py: Int) -> (Int, Int, Int)? {
        guard px >= 0, py >= 0, px < cg.width, py < cg.height else { return nil }
        let frameId = ObjectIdentifier(cg)

        configLock.lock()
        if cachedPixelBufferFrameId == frameId, let buf = cachedPixelBuffer {
            configLock.unlock()
            return buf.rgbAtLocalPixel(lx: px, ly: py)
        }
        let isSameCachedFrame = (cachedScreenCG === cg)
        if isSameCachedFrame {
            cachedPixelSampleHits += 1
        }
        let shouldPromote = isSameCachedFrame && cachedPixelSampleHits >= 2
        configLock.unlock()

        if shouldPromote, let fullBuf = ScreenPixelBuffer(cgImage: cg, scale: mapper.scale) {
            configLock.lock()
            if cachedScreenCG === cg {
                cachedPixelBufferFrameId = frameId
                cachedPixelBuffer = fullBuf
            }
            configLock.unlock()
            return fullBuf.rgbAtLocalPixel(lx: px, ly: py)
        }

        // 单点快路径：使用共享 ColorSpace + 栈上 4 字节缓冲，零全屏内存分配
        guard let onePxCG = cg.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)) else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = pixel.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: 1,
                      height: 1,
                      bitsPerComponent: 8,
                      bytesPerRow: 4,
                      space: sharedSRGBColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(onePxCG, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    /// 获取逻辑点 (x, y) 处的 RGB 三元组与 "#RRGGBB"
    static func getColorRGBAtPt(x: Double, y: Double) -> [String: Any]? {
        autoreleasepool {
            guard let (cg, mapper) = captureScreenCGImage() else { return nil }
            let px = Int((x * mapper.scale).rounded())
            let py = Int((y * mapper.scale).rounded())
            guard let (r, g, b) = readPixelRGB(cg: cg, mapper: mapper, px: px, py: py) else { return nil }
            return [
                "r": r,
                "g": g,
                "b": b,
                "hex": formatHexColor(r: r, g: g, b: b)
            ]
        }
    }

    /// 获取逻辑点 (x, y) 处的 "#RRGGBB" 颜色（同帧多次取色自动复用整帧像素缓冲）
    static func getColorAtPt(x: Double, y: Double) -> String {
        autoreleasepool {
            guard let (cg, mapper) = captureScreenCGImage() else { return "" }
            let px = Int((x * mapper.scale).rounded())
            let py = Int((y * mapper.scale).rounded())
            guard let (r, g, b) = readPixelRGB(cg: cg, mapper: mapper, px: px, py: py) else { return "" }
            return formatHexColor(r: r, g: g, b: b)
        }
    }

    /// 比对指定逻辑点颜色（支持 "|" 多色联合、"#RGB"、"rgb(r,g,b)" 与 "#RRGGBB-#DRDGDB" 偏色语法）
    static func matchColorAtPt(x: Double, y: Double, hex: String, similarity: Double = 0.92) -> Bool {
        autoreleasepool {
            let specs = parseColorSpecs(hex)
            guard !specs.isEmpty, let (cg, mapper) = captureScreenCGImage() else {
                return false
            }
            let px = Int((x * mapper.scale).rounded())
            let py = Int((y * mapper.scale).rounded())
            guard let actual = readPixelRGB(cg: cg, mapper: mapper, px: px, py: py) else {
                return false
            }
            let sim = min(max(similarity, 0.5), 1.0)
            let tol = Int(((1.0 - sim) * 255.0).rounded())
            return colorMatchesAny(actual, specs: specs, tolerance: tol)
        }
    }

    /// 批量多点同时比色（自动计算所有点最小包络框，单帧一次解码校验全部坐标点，零重复截屏）
    static func matchColorsAtPts(
        points: [(Double, Double, String)],
        similarity: Double = 0.92
    ) -> Bool {
        autoreleasepool {
            guard !points.isEmpty, let (cg, mapper) = captureScreenCGImage() else { return false }
            var parsed: [(px: Int, py: Int, specs: [ColorSpec])] = []
            parsed.reserveCapacity(points.count)
            var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
            for (xPt, yPt, hex) in points {
                let specs = parseColorSpecs(hex)
                guard !specs.isEmpty else { return false }
                let px = Int((xPt * mapper.scale).rounded())
                let py = Int((yPt * mapper.scale).rounded())
                guard px >= 0, py >= 0, px < cg.width, py < cg.height else { return false }
                parsed.append((px, py, specs))
                minX = min(minX, px)
                minY = min(minY, py)
                maxX = max(maxX, px)
                maxY = max(maxY, py)
            }
            let sim = min(max(similarity, 0.5), 1.0)
            let tol = Int(((1.0 - sim) * 255.0).rounded())

            // 若已有全帧像素缓冲直接零拷贝校验，否则只裁剪最小包络框一次解码
            let frameId = ObjectIdentifier(cg)
            configLock.lock()
            let existingFull = (cachedPixelBufferFrameId == frameId) ? cachedPixelBuffer : nil
            configLock.unlock()

            if let buf = existingFull {
                for item in parsed {
                    guard let actual = buf.rgbAtLocalPixel(lx: item.px, ly: item.py),
                          colorMatchesAny(actual, specs: item.specs, tolerance: tol) else {
                        return false
                    }
                }
                return true
            }

            let boxW = maxX - minX + 1
            let boxH = maxY - minY + 1
            let cropRect = CGRect(x: minX, y: minY, width: boxW, height: boxH)
            guard let targetCG = (boxW < cg.width || boxH < cg.height) ? cg.cropping(to: cropRect) : cg,
                  let buf = ScreenPixelBuffer(cgImage: targetCG, scale: mapper.scale, offsetXPx: minX, offsetYPx: minY) else {
                return false
            }
            for item in parsed {
                guard let actual = buf.rgbAtGlobalPixel(px: item.px, py: item.py),
                      colorMatchesAny(actual, specs: item.specs, tolerance: tol) else {
                    return false
                }
            }
            return true
        }
    }

    /// 多点找色（支持 "|" 多色联合、"#RRGGBB-#DRDGDB" 偏色语法与局部 ROI 预裁剪解码，大幅降低 2GB 老机型内存峰值）
    static func findMultiColor(
        firstHex: String,
        offsetsPt: [(Double, Double, String)],
        regionPt: NodeRect? = nil,
        similarity: Double = 0.92,
        stepPt: Int = 2
    ) -> CGPoint? {
        autoreleasepool {
        let firstSpecs = parseColorSpecs(firstHex)
        guard !firstSpecs.isEmpty,
              let (cg, mapper) = captureScreenCGImage() else {
            return nil
        }

        var parsedOffsets: [(Int, Int, [ColorSpec])] = []
        var minOffX = 0, maxOffX = 0, minOffY = 0, maxOffY = 0
        for (dxPt, dyPt, hex) in offsetsPt {
            let specs = parseColorSpecs(hex)
            guard !specs.isEmpty else { return nil }
            let dxPx = Int((dxPt * mapper.scale).rounded())
            let dyPx = Int((dyPt * mapper.scale).rounded())
            parsedOffsets.append((dxPx, dyPx, specs))
            minOffX = min(minOffX, dxPx)
            maxOffX = max(maxOffX, dxPx)
            minOffY = min(minOffY, dyPx)
            maxOffY = max(maxOffY, dyPx)
        }

        var minX = 0, minY = 0, maxX = cg.width - 1, maxY = cg.height - 1
        if let r = regionPt {
            guard !r.isEmpty else { return nil }
            let rawMinX = Int((r.x * mapper.scale).rounded(.down))
            let rawMinY = Int((r.y * mapper.scale).rounded(.down))
            let rawMaxX = Int(((r.x + r.width) * mapper.scale).rounded(.up)) - 1
            let rawMaxY = Int(((r.y + r.height) * mapper.scale).rounded(.up)) - 1
            if rawMaxX < 0 || rawMaxY < 0 || rawMinX >= cg.width || rawMinY >= cg.height {
                return nil
            }
            minX = max(0, rawMinX)
            minY = max(0, rawMinY)
            maxX = min(cg.width - 1, rawMaxX)
            maxY = min(cg.height - 1, rawMaxY)
        }
        guard minX <= maxX, minY <= maxY else { return nil }

        // 按搜索区域 + 偏移包络框做最小化裁剪解码
        let decodeMinX = max(0, minX + minOffX)
        let decodeMinY = max(0, minY + minOffY)
        let decodeMaxX = min(cg.width - 1, maxX + maxOffX)
        let decodeMaxY = min(cg.height - 1, maxY + maxOffY)
        let decodeRect = CGRect(
            x: decodeMinX,
            y: decodeMinY,
            width: max(1, decodeMaxX - decodeMinX + 1),
            height: max(1, decodeMaxY - decodeMinY + 1)
        )
        guard let targetCG = (decodeRect.width < CGFloat(cg.width) || decodeRect.height < CGFloat(cg.height))
                ? cg.cropping(to: decodeRect)
                : cg,
              let buf = ScreenPixelBuffer(
                  cgImage: targetCG,
                  scale: mapper.scale,
                  offsetXPx: Int(decodeRect.minX),
                  offsetYPx: Int(decodeRect.minY)
              ) else {
            return nil
        }

        let sim = min(max(similarity, 0.5), 1.0)
        let tol = Int(((1.0 - sim) * 255.0).rounded())
        let areaPx = (maxX - minX + 1) * (maxY - minY + 1)
        let stepPx: Int
        if stepPt <= 1 {
            stepPx = 1
        } else if areaPx <= 320 * 320 {
            stepPx = min(2, max(1, stepPt))
        } else {
            stepPx = min(3, max(2, Int(mapper.scale.rounded())))
        }

        var py = minY
        while py <= maxY {
            var px = minX
            while px <= maxX {
                if let c0 = buf.rgbAtGlobalPixel(px: px, py: py),
                   colorMatchesAny(c0, specs: firstSpecs, tolerance: tol) {
                    var allHit = true
                    for (dx, dy, expectedSpecs) in parsedOffsets {
                        guard let cn = buf.rgbAtGlobalPixel(px: px + dx, py: py + dy),
                              colorMatchesAny(cn, specs: expectedSpecs, tolerance: tol) else {
                            allHit = false
                            break
                        }
                    }
                    if allHit {
                        return CGPoint(x: Double(px) / mapper.scale, y: Double(py) / mapper.scale)
                    }
                }
                px += stepPx
            }
            py += stepPx
        }
        return nil
        } // autoreleasepool
    }

    /// 区域聚类找全色（支持 "|" 多色联合、偏色语法与空间半径去重聚类，避免返回密集邻接噪点）
    static func findAllColors(
        hex: String,
        regionPt: NodeRect? = nil,
        similarity: Double = 0.92,
        stepPt: Int = 2,
        maxResults: Int = 50,
        clusterRadiusPt: Double = 10.0
    ) -> [[String: Any]] {
        autoreleasepool {
            let specs = parseColorSpecs(hex)
            guard !specs.isEmpty, let (cg, mapper) = captureScreenCGImage() else { return [] }

            var minX = 0, minY = 0, maxX = cg.width - 1, maxY = cg.height - 1
            if let r = regionPt {
                guard !r.isEmpty else { return [] }
                let rawMinX = Int((r.x * mapper.scale).rounded(.down))
                let rawMinY = Int((r.y * mapper.scale).rounded(.down))
                let rawMaxX = Int(((r.x + r.width) * mapper.scale).rounded(.up)) - 1
                let rawMaxY = Int(((r.y + r.height) * mapper.scale).rounded(.up)) - 1
                if rawMaxX < 0 || rawMaxY < 0 || rawMinX >= cg.width || rawMinY >= cg.height { return [] }
                minX = max(0, rawMinX)
                minY = max(0, rawMinY)
                maxX = min(cg.width - 1, rawMaxX)
                maxY = min(cg.height - 1, rawMaxY)
            }
            guard minX <= maxX, minY <= maxY else { return [] }

            let decodeRect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            guard let targetCG = (decodeRect.width < CGFloat(cg.width) || decodeRect.height < CGFloat(cg.height))
                    ? cg.cropping(to: decodeRect)
                    : cg,
                  let buf = ScreenPixelBuffer(
                      cgImage: targetCG,
                      scale: mapper.scale,
                      offsetXPx: minX,
                      offsetYPx: minY
                  ) else {
                return []
            }

            let sim = min(max(similarity, 0.5), 1.0)
            let tol = Int(((1.0 - sim) * 255.0).rounded())
            let stepPx = max(1, Int((Double(max(1, stepPt)) * mapper.scale).rounded()))
            let cap = max(1, min(maxResults, 500))
            let minDistSq = max(0.0, clusterRadiusPt) * max(0.0, clusterRadiusPt)

            var keptPts: [(x: Double, y: Double, hex: String)] = []
            keptPts.reserveCapacity(min(cap, 64))

            var py = minY
            while py <= maxY {
                var px = minX
                while px <= maxX {
                    if let c = buf.rgbAtGlobalPixel(px: px, py: py),
                       colorMatchesAny(c, specs: specs, tolerance: tol) {
                        let xPt = Double(px) / mapper.scale
                        let yPt = Double(py) / mapper.scale
                        var near = false
                        if minDistSq > 0 {
                            for p in keptPts {
                                let dx = p.x - xPt
                                let dy = p.y - yPt
                                if dx * dx + dy * dy < minDistSq {
                                    near = true
                                    break
                                }
                            }
                        }
                        if !near {
                            keptPts.append((xPt, yPt, formatHexColor(r: c.0, g: c.1, b: c.2)))
                            if keptPts.count >= cap {
                                return keptPts.map {
                                    [
                                        "x": ($0.x * 10.0).rounded() / 10.0,
                                        "y": ($0.y * 10.0).rounded() / 10.0,
                                        "hex": $0.hex
                                    ]
                                }
                            }
                        }
                    }
                    px += stepPx
                }
                py += stepPx
            }
            return keptPts.map {
                [
                    "x": ($0.x * 10.0).rounded() / 10.0,
                    "y": ($0.y * 10.0).rounded() / 10.0,
                    "hex": $0.hex
                ]
            }
        }
    }

    /// 局部区域像素变动百分比采样对比（返回 0.0~100.0 变动百分比与 1KB 轻量快照 token，专治直播卡顿/页面加载完成检测）
    static func compareRegionChange(
        regionPt: NodeRect? = nil,
        prevToken: String? = nil,
        pixelDiffThreshold: Int = 18
    ) -> [String: Any] {
        autoreleasepool {
            guard let (fullCG, mapper) = captureScreenCGImage(bypassCache: true) else {
                return ["ok": false, "error": "截屏失败", "percent": 0.0, "changed": false]
            }
            var targetCG = fullCG
            if let region = regionPt, !region.isEmpty {
                let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
                let cropPx = CGRect(
                    x: region.x * mapper.scale,
                    y: region.y * mapper.scale,
                    width: region.width * mapper.scale,
                    height: region.height * mapper.scale
                ).intersection(fullBoundsPx).integral
                guard cropPx.width >= 2, cropPx.height >= 2, let cropped = fullCG.cropping(to: cropPx) else {
                    return ["ok": false, "error": "区域超出屏幕边界", "percent": 0.0, "changed": false]
                }
                targetCG = cropped
            } else {
                // 全屏默认裁掉顶部状态栏时钟与底部指示条，避免跳秒误报画面变化
                let topCut = min(Double(fullCG.height) * 0.12, 48.0 * mapper.scale)
                let botCut = min(Double(fullCG.height) * 0.06, 24.0 * mapper.scale)
                let cropH = max(8.0, Double(fullCG.height) - topCut - botCut)
                let rect = CGRect(x: 0, y: topCut, width: Double(fullCG.width), height: cropH).integral
                if let cropped = fullCG.cropping(to: rect) {
                    targetCG = cropped
                }
            }

            let gw = 32
            let gh = 32
            let total = gw * gh
            var rgba = [UInt8](repeating: 0, count: total * 4)
            let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: gw,
                          height: gh,
                          bitsPerComponent: 8,
                          bytesPerRow: gw * 4,
                          space: sharedSRGBColorSpace,
                          bitmapInfo: bmpInfo
                      ) else { return false }
                ctx.interpolationQuality = .low
                ctx.draw(targetCG, in: CGRect(x: 0, y: 0, width: gw, height: gh))
                return true
            }
            guard ok else {
                return ["ok": false, "error": "画面下采样失败", "percent": 0.0, "changed": false]
            }

            var luma = [UInt8](repeating: 0, count: total)
            for i in 0..<total {
                let off = i * 4
                let y = (Int(rgba[off]) * 30 + Int(rgba[off + 1]) * 59 + Int(rgba[off + 2]) * 11) / 100
                luma[i] = UInt8(min(255, max(0, y)))
            }
            let curData = Data(luma)
            let newToken = curData.base64EncodedString()

            guard let prevB64 = prevToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prevB64.isEmpty,
                  let prevData = Data(base64Encoded: prevB64),
                  prevData.count == total else {
                return [
                    "ok": true,
                    "percent": 0.0,
                    "changedPixels": 0,
                    "totalPixels": total,
                    "changed": false,
                    "token": newToken
                ]
            }

            let thr = max(1, min(200, pixelDiffThreshold))
            var diffCnt = 0
            prevData.withUnsafeBytes { prevRaw in
                if let pBase = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    for i in 0..<total {
                        if abs(Int(luma[i]) - Int(pBase[i])) >= thr {
                            diffCnt += 1
                        }
                    }
                }
            }
            let pct = (Double(diffCnt) * 100.0 / Double(total))
            let roundedPct = (pct * 100.0).rounded() / 100.0
            return [
                "ok": true,
                "percent": roundedPct,
                "changedPixels": diffCnt,
                "totalPixels": total,
                "changed": diffCnt > 0,
                "token": newToken
            ]
        }
    }

    /// 零像素解码读取本地图片文件尺寸与体积（基于 ImageIO 元数据头读取，保护 2GB 老机型内存）
    static func getImageSize(path: String) -> [String: Any]? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = AccelerateTemplateMatcher.resolveTemplateFileURL(trimmed) ?? JSFileSystemBridge.resolveSafeDataURL(trimmed),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           w > 0, h > 0 {
            return [
                "width": w,
                "height": h,
                "bytes": fileSize,
                "path": trimmed
            ]
        }
        // 兜底 UIImage
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data), let cg = img.cgImage {
            return [
                "width": cg.width,
                "height": cg.height,
                "bytes": data.count,
                "path": trimmed
            ]
        }
        return nil
    }

    /// 将沙盒图片或模板图缩放到指定宽高并保存至 Documents/data（若 width 或 height <= 0 自动等比缩放）
    static func resizeImage(
        sourcePath: String,
        destRelPath: String,
        targetWidth: Int,
        targetHeight: Int,
        quality: Double = 0.88
    ) -> [String: Any] {
        autoreleasepool {
            let trimmedSrc = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDst = destRelPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSrc.isEmpty, !trimmedDst.isEmpty else {
                return ["ok": false, "error": "源路径与目标路径不能为空"]
            }
            guard let srcURL = AccelerateTemplateMatcher.resolveTemplateFileURL(trimmedSrc) ?? JSFileSystemBridge.resolveSafeDataURL(trimmedSrc),
                  let data = try? Data(contentsOf: srcURL),
                  let uiImg = UIImage(data: data),
                  let cgImg = uiImg.cgImage else {
                return ["ok": false, "error": "未找到或无法解码源图片: \(trimmedSrc)"]
            }
            let srcW = cgImg.width
            let srcH = cgImg.height
            guard srcW > 0, srcH > 0 else {
                return ["ok": false, "error": "源图片尺寸异常"]
            }

            var outW = targetWidth
            var outH = targetHeight
            if outW <= 0 && outH <= 0 {
                outW = srcW
                outH = srcH
            } else if outW <= 0 {
                outH = max(1, min(outH, 4096))
                outW = max(1, Int((Double(srcW) * Double(outH) / Double(srcH)).rounded()))
            } else if outH <= 0 {
                outW = max(1, min(outW, 4096))
                outH = max(1, Int((Double(srcH) * Double(outW) / Double(srcW)).rounded()))
            } else {
                outW = max(1, min(outW, 4096))
                outH = max(1, min(outH, 4096))
            }

            let bytesPerRow = outW * 4
            var outBuf = [UInt8](repeating: 0, count: outH * bytesPerRow)
            let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let resizedCG: CGImage? = outBuf.withUnsafeMutableBytes { ptr -> CGImage? in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: outW,
                          height: outH,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: sharedSRGBColorSpace,
                          bitmapInfo: bmpInfo
                      ) else { return nil }
                ctx.interpolationQuality = .high
                ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
                return ctx.makeImage()
            }
            guard let finalCG = resizedCG else {
                return ["ok": false, "error": "图片缩放光栅化失败"]
            }

            let outImg = UIImage(cgImage: finalCG)
            let lowerDst = trimmedDst.lowercased()
            let encoded: Data?
            if lowerDst.hasSuffix(".png") {
                encoded = outImg.pngData()
            } else {
                encoded = outImg.jpegData(compressionQuality: CGFloat(min(max(quality, 0.1), 1.0)))
            }
            guard let outData = encoded, JSFileSystemBridge.writeRawData(relativePath: trimmedDst, data: outData) else {
                return ["ok": false, "error": "编码或写入目标图片失败: \(trimmedDst)"]
            }
            return [
                "ok": true,
                "path": trimmedDst,
                "width": outW,
                "height": outH,
                "bytes": outData.count
            ]
        }
    }

    // MARK: - 原生二维码识别 (scanQRCode) 与防卡死画面感知指纹 (computeScreenVisualHash)

    static func scanQRCode(regionPt: NodeRect? = nil) -> String? {
        autoreleasepool {
        guard let (fullCG, mapper) = captureScreenCGImage() else { return nil }
        var targetCG = fullCG
        if let region = regionPt {
            guard !region.isEmpty else { return nil }
            let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
            let cropPx = CGRect(
                x: region.x * mapper.scale,
                y: region.y * mapper.scale,
                width: region.width * mapper.scale,
                height: region.height * mapper.scale
            ).intersection(fullBoundsPx).integral
            guard cropPx.width >= 8, cropPx.height >= 8, let cropped = fullCG.cropping(to: cropPx) else {
                return nil
            }
            targetCG = cropped
        }

        var payloadOut: String?
        let req = VNDetectBarcodesRequest { request, _ in
            guard let results = request.results as? [VNBarcodeObservation] else { return }
            for obs in results {
                if let str = obs.payloadStringValue, !str.isEmpty {
                    payloadOut = str
                    break
                }
            }
        }
        let handler = VNImageRequestHandler(cgImage: targetCG, options: [:])
        try? handler.perform([req])
        return payloadOut
        }
    }

    /// 排除顶部 48pt 系统状态栏时钟与底部导航条后，提取 16x16=256bit 画面中心感知均值哈希（耗时 <1.5ms，用于检测 30 秒内画面是否变化/黑屏冻死）
    static func computeScreenVisualHash() -> String {
        autoreleasepool {
        guard let (fullCG, mapper) = captureScreenCGImage(bypassCache: true) else { return "" }
        let topCutPx = min(Double(fullCG.height) * 0.12, 48.0 * mapper.scale)
        let bottomCutPx = min(Double(fullCG.height) * 0.06, 24.0 * mapper.scale)
        let cropH = max(8.0, Double(fullCG.height) - topCutPx - bottomCutPx)
        let cropRect = CGRect(x: 0, y: topCutPx, width: Double(fullCG.width), height: cropH).integral
        let targetCG = fullCG.cropping(to: cropRect) ?? fullCG

        let gw = 16
        let gh = 16
        let count = gw * gh
        var rgba = [UInt8](repeating: 0, count: count * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return "" }
        let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: gw,
                      height: gh,
                      bitsPerComponent: 8,
                      bytesPerRow: gw * 4,
                      space: cs,
                      bitmapInfo: bmpInfo
                  ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(targetCG, in: CGRect(x: 0, y: 0, width: gw, height: gh))
            return true
        }
        guard ok else { return "" }

        var luma = [Int](repeating: 0, count: count)
        var sum = 0
        for i in 0..<count {
            let off = i * 4
            let y = (Int(rgba[off]) * 30 + Int(rgba[off + 1]) * 59 + Int(rgba[off + 2]) * 11) / 100
            luma[i] = y
            sum += y
        }
        let mean = sum / count
        var hexOut = ""
        hexOut.reserveCapacity(64)
        for nibIdx in 0..<64 {
            var nibble = 0
            let base = nibIdx * 4
            for b in 0..<4 {
                if luma[base + b] >= mean {
                    nibble |= (1 << (3 - b))
                }
            }
            hexOut.append(String(format: "%x", nibble))
        }
        return hexOut
        }
    }

    // MARK: - 原生高清二维码生成 (generateQRCode) 与拼图滑块验证码缺口高速定位 (detectSliderGap)

    private static let sharedQRCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 内存级截取当前帧并锁入当前线程帧缓存（供单帧多次比色/找色/找图/裁切零重复截屏）
    static func captureFrameSnapshot(saveRelPath: String? = nil) -> [String: Any] {
        autoreleasepool {
            guard let (cgImg, mapper) = captureScreenCGImage(bypassCache: false) else {
                return ["ok": false, "error": "截屏失败（可能未激活或锁屏）"]
            }
            var result: [String: Any] = [
                "ok": true,
                "width": mapper.screenWidthPt,
                "height": mapper.screenHeightPt,
                "scale": mapper.scale,
                "pixelWidth": cgImg.width,
                "pixelHeight": cgImg.height
            ]
            if let rel = saveRelPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rel.isEmpty {
                let saveRes = saveScreenshot(relativePath: rel, regionPt: nil, quality: 0.92)
                result["path"] = saveRes["path"] ?? rel
                result["saved"] = saveRes["ok"] ?? false
            }
            return result
        }
    }

    /// 内存级裁切当前屏幕（或沙盒已有图片）指定逻辑/像素区域并保存为 PNG（对齐竞品裁图能力，0 字节包体增量）
    static func cropImage(
        sourcePath: String?,
        regionPt: NodeRect,
        saveRelPath: String?
    ) -> [String: Any] {
        autoreleasepool {
            guard regionPt.width >= 1, regionPt.height >= 1 else {
                return ["ok": false, "error": "裁切宽高必须 >= 1"]
            }
            let cgImg: CGImage
            let effectiveScale: Double
            if let raw = sourcePath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                guard let url = AccelerateTemplateMatcher.resolveTemplateFileURL(raw) ?? JSFileSystemBridge.resolveSafeDataURL(raw),
                      let data = try? Data(contentsOf: url),
                      let loaded = UIImage(data: data),
                      let loadedCG = loaded.cgImage else {
                    return ["ok": false, "error": "未找到源图片: \(raw)"]
                }
                cgImg = loadedCG
                effectiveScale = 1.0
            } else {
                guard let (capturedCG, mapper) = captureScreenCGImage(bypassCache: false) else {
                    return ["ok": false, "error": "无法获取图像帧数据"]
                }
                cgImg = capturedCG
                effectiveScale = mapper.scale
            }
            let pxX = max(0, Int((regionPt.x * effectiveScale).rounded()))
            let pxY = max(0, Int((regionPt.y * effectiveScale).rounded()))
            let pxW = min(cgImg.width - pxX, max(1, Int((regionPt.width * effectiveScale).rounded())))
            let pxH = min(cgImg.height - pxY, max(1, Int((regionPt.height * effectiveScale).rounded())))
            guard pxW >= 1, pxH >= 1,
                  let cropped = cgImg.cropping(to: CGRect(x: pxX, y: pxY, width: pxW, height: pxH)),
                  let pngData = UIImage(cgImage: cropped).pngData() else {
                return ["ok": false, "error": "裁切区域超出图片边界或编码失败"]
            }
            let cleanRel = (saveRelPath?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "crops/crop_\(Int(Date().timeIntervalSince1970 * 1000)).png"
            let finalRel = cleanRel.lowercased().hasSuffix(".png") ? cleanRel : (cleanRel + ".png")
            guard JSFileSystemBridge.writeRawData(relativePath: finalRel, data: pngData) else {
                return ["ok": false, "error": "保存裁切图失败: \(finalRel)"]
            }
            return [
                "ok": true,
                "path": finalRel,
                "width": pxW,
                "height": pxH,
                "bytes": pngData.count
            ]
        }
    }

    static func generateQRCode(
        text: String,
        saveRelPath: String? = nil,
        sizePx: Int = 360
    ) -> [String: Any] {
        autoreleasepool {
            guard !text.isEmpty else {
                return ["ok": false, "error": "二维码文本内容不能为空"]
            }
            let targetSize = min(max(sizePx, 96), 2048)
            guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
                return ["ok": false, "error": "系统不支持 CIQRCodeGenerator"]
            }
            filter.setValue(Data(text.utf8), forKey: "inputMessage")
            filter.setValue("M", forKey: "inputCorrectionLevel")
            guard let outputCI = filter.outputImage else {
                return ["ok": false, "error": "生成二维码矩阵失败"]
            }
            let extent = outputCI.extent.integral
            guard extent.width > 0, extent.height > 0 else {
                return ["ok": false, "error": "二维码尺寸异常"]
            }
            let scaleX = CGFloat(targetSize) / extent.width
            let scaleY = CGFloat(targetSize) / extent.height
            let transformed = outputCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            guard let cgImg = Self.sharedQRCIContext.createCGImage(transformed, from: transformed.extent),
                  let pngData = UIImage(cgImage: cgImg).pngData() else {
                return ["ok": false, "error": "编码二维码 PNG 失败"]
            }

            let cleanRel = (saveRelPath?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "qr/latest_qr.png"
            let finalRel = cleanRel.lowercased().hasSuffix(".png") ? cleanRel : (cleanRel + ".png")
            guard JSFileSystemBridge.writeRawData(relativePath: finalRel, data: pngData),
                  let savedURL = JSFileSystemBridge.resolveSafeDataURL(finalRel) else {
                return ["ok": false, "error": "写入二维码文件失败: \(finalRel)"]
            }
            return [
                "ok": true,
                "path": finalRel,
                "fullPath": savedURL.path,
                "width": cgImg.width,
                "height": cgImg.height,
                "bytes": pngData.count
            ]
        }
    }

    /// 基于 1x 亮度图 Sobel 垂直凹槽边缘峰值 + 水平描边 + 内部暗影对比度三重特征，5~10ms 定位拼图滑块验证码缺口位置
    static func detectSliderGap(
        regionPt: NodeRect? = nil,
        skipLeftRatio: Double = 0.24,
        expectedBoxSizePt: Int = 0
    ) -> [String: Any]? {
        autoreleasepool {
            guard let (fullCG, mapper) = captureScreenCGImage() else { return nil }
            let screenW = mapper.screenWidthPt
            let screenH = mapper.screenHeightPt
            let searchRegion: NodeRect
            if let explicit = regionPt {
                guard !explicit.isEmpty else { return nil }
                searchRegion = explicit
            } else {
                // 默认聚焦常见弹窗滑块验证码拼图主卡区域
                searchRegion = NodeRect(
                    x: screenW * 0.05,
                    y: screenH * 0.20,
                    width: screenW * 0.90,
                    height: screenH * 0.48
                )
            }

            let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
            let cropPx = CGRect(
                x: searchRegion.x * mapper.scale,
                y: searchRegion.y * mapper.scale,
                width: searchRegion.width * mapper.scale,
                height: searchRegion.height * mapper.scale
            ).intersection(fullBoundsPx).integral
            let rw = Int((Double(cropPx.width) / mapper.scale).rounded())
            let rh = Int((Double(cropPx.height) / mapper.scale).rounded())
            guard rw >= 72, rh >= 42, let croppedCG = fullCG.cropping(to: cropPx) else {
                return nil
            }

            // 光栅化为 1x 逻辑点灰度矩阵 (0..255)
            var rgba = [UInt8](repeating: 0, count: rw * rh * 4)
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let drawn = rgba.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: rw,
                          height: rh,
                          bitsPerComponent: 8,
                          bytesPerRow: rw * 4,
                          space: cs,
                          bitmapInfo: bmpInfo
                      ) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(croppedCG, in: CGRect(x: 0, y: 0, width: rw, height: rh))
                return true
            }
            guard drawn else { return nil }

            var luma = [Float](repeating: 0, count: rw * rh)
            for i in 0..<(rw * rh) {
                let off = i * 4
                luma[i] = Float(rgba[off]) * 0.299 + Float(rgba[off + 1]) * 0.587 + Float(rgba[off + 2]) * 0.114
            }

            let boxSize: Int
            if expectedBoxSizePt >= 24 && expectedBoxSizePt <= min(rw / 2, rh - 6) {
                boxSize = expectedBoxSizePt
            } else {
                boxSize = min(max(36, Int((Double(min(rw, rh)) * 0.24).rounded())), 56)
            }
            let safeRatio = min(max(skipLeftRatio, 0.10), 0.65)
            let startX = max(boxSize / 2 + 8, Int((Double(rw) * safeRatio).rounded()))
            let endX = rw - boxSize - 4
            let startY = 4
            let endY = rh - boxSize - 4
            guard startX < endX, startY < endY else { return nil }

            // 预计算水平梯度 |Gx| 与垂直梯度 |Gy|
            var gxAbs = [Float](repeating: 0, count: rw * rh)
            var gyAbs = [Float](repeating: 0, count: rw * rh)
            for y in 1..<(rh - 1) {
                let rowOff = y * rw
                for x in 1..<(rw - 1) {
                    let idx = rowOff + x
                    gxAbs[idx] = abs(luma[idx + 1] - luma[idx - 1])
                    gyAbs[idx] = abs(luma[idx + rw] - luma[idx - rw])
                }
            }

            // 1. 构造纵向列前缀和（左边缘 max(gx[x], gx[x+1]) 与右边缘 max(gx[x], gx[x-1])），O(1) 计算整条竖边均值
            var colPrefR = [Float](repeating: 0, count: (rh + 1) * rw)
            var colPrefL = [Float](repeating: 0, count: (rh + 1) * rw)
            for y in 0..<rh {
                let srcRow = y * rw
                let prevPrefRow = y * rw
                let nextPrefRow = (y + 1) * rw
                for x in 0..<rw {
                    let curG = gxAbs[srcRow + x]
                    let pairR = (x + 1 < rw) ? max(curG, gxAbs[srcRow + x + 1]) : curG
                    let pairL = (x > 0) ? max(curG, gxAbs[srcRow + x - 1]) : curG
                    colPrefR[nextPrefRow + x] = colPrefR[prevPrefRow + x] + pairR
                    colPrefL[nextPrefRow + x] = colPrefL[prevPrefRow + x] + pairL
                }
            }

            // 2. 构造横向行前缀和（上边缘 max(gy[y], gy[y+1]) 与下边缘 max(gy[y], gy[y-1])），O(1) 计算整条横边均值
            let rowStride = rw + 1
            var rowPrefD = [Float](repeating: 0, count: rh * rowStride)
            var rowPrefU = [Float](repeating: 0, count: rh * rowStride)
            for y in 0..<rh {
                let srcRow = y * rw
                let prefRow = y * rowStride
                var accD: Float = 0
                var accU: Float = 0
                for x in 0..<rw {
                    let curG = gyAbs[srcRow + x]
                    let pairD = (y + 1 < rh) ? max(curG, gyAbs[(y + 1) * rw + x]) : curG
                    let pairU = (y > 0) ? max(curG, gyAbs[(y - 1) * rw + x]) : curG
                    accD += pairD
                    accU += pairU
                    rowPrefD[prefRow + x + 1] = accD
                    rowPrefU[prefRow + x + 1] = accU
                }
            }

            // 3. 构造二维亮度积分图 (Summed-Area Table, Double 防大图像精度截断)，O(1) 计算任意框内全像素平均亮度
            let satW = rw + 1
            var lumaSAT = [Double](repeating: 0, count: (rh + 1) * satW)
            for y in 0..<rh {
                let srcRow = y * rw
                let prevSatRow = y * satW
                let curSatRow = (y + 1) * satW
                var rowSum: Double = 0
                for x in 0..<rw {
                    rowSum += Double(luma[srcRow + x])
                    lumaSAT[curSatRow + x + 1] = lumaSAT[prevSatRow + x + 1] + rowSum
                }
            }

            var bestScore: Float = -1.0
            var secondClusterScore: Float = 0.0
            var bestX = startX
            var bestY = startY

            let vMargin = max(3, boxSize / 6)
            let edgeSpanCount = max(1, (boxSize - 1) - 2 * vMargin + 1)
            let invEdgeCount = 1.0 / Float(edgeSpanCount)
            let innerSide = max(1, boxSize - 10)
            let invInnerArea = 1.0 / Double(innerSide * innerSide)

            // 逐像素 O(1) 评估全部候选滑块凹槽框（相比 4 层嵌套循环提速 10~25x，老机型耗时 <2ms 且精度更高）
            var colBestScores = [Float](repeating: 0, count: rw)
            for x in startX...endX {
                let xRight = x + boxSize - 1
                let hx1 = x + vMargin
                let hx2 = xRight - vMargin
                let ix1 = x + 5
                let ix2 = xRight - 5
                let leftOutX = max(1, x - 5)
                let rightOutX = min(rw - 2, xRight + 5)
                var colMax: Float = 0

                for y in startY...endY {
                    let yBottom = y + boxSize - 1
                    let vy1 = y + vMargin
                    let vy2 = yBottom - vMargin

                    // 1. 左右两道竖直凹槽边梯度均值 O(1)
                    let leftEdge = colPrefR[(vy2 + 1) * rw + x] - colPrefR[vy1 * rw + x]
                    let rightEdge = colPrefL[(vy2 + 1) * rw + xRight] - colPrefL[vy1 * rw + xRight]
                    let vScore = (leftEdge + rightEdge * 0.75) * invEdgeCount

                    // 2. 上下两道水平凹槽边梯度均值 O(1)
                    let topRow = y * rowStride
                    let botRow = yBottom * rowStride
                    let topEdge = rowPrefD[topRow + hx2 + 1] - rowPrefD[topRow + hx1]
                    let botEdge = rowPrefU[botRow + hx2 + 1] - rowPrefU[botRow + hx1]
                    let hScore = (topEdge + botEdge * 0.85) * invEdgeCount

                    // 3. 缺口框内中心暗影与框外邻域亮度差 O(1)
                    let iy1 = y + 5
                    let iy2 = yBottom - 5
                    let innerSum = lumaSAT[(iy2 + 1) * satW + (ix2 + 1)]
                        - lumaSAT[iy1 * satW + (ix2 + 1)]
                        - lumaSAT[(iy2 + 1) * satW + ix1]
                        + lumaSAT[iy1 * satW + ix1]
                    let innerMean = Float(innerSum * invInnerArea)
                    let midY = y + boxSize / 2
                    let outerMean = (luma[midY * rw + leftOutX] + luma[midY * rw + rightOutX]) * 0.5
                    let darkDiff = max(outerMean - innerMean, abs(outerMean - innerMean) * 0.45)

                    let total = vScore * 0.52 + hScore * 0.28 + min(darkDiff, 95.0) * 0.35
                    if total > colMax {
                        colMax = total
                    }
                    if total > bestScore {
                        bestScore = total
                        bestX = x
                        bestY = y
                    }
                }
                colBestScores[x] = colMax
            }

            guard bestScore >= 16.0 else { return nil }
            for x in startX...endX where abs(x - bestX) > boxSize {
                if colBestScores[x] > secondClusterScore {
                    secondClusterScore = colBestScores[x]
                }
            }

            let distinctiveness = bestScore / max(1.0, secondClusterScore + 12.0)
            let rawConf = min(0.99, max(0.35, Double((bestScore - 14.0) / 72.0) * 0.65 + Double(min(distinctiveness, 1.8) / 1.8) * 0.35))

            let originXPt = Double(cropPx.minX) / mapper.scale
            let originYPt = Double(cropPx.minY) / mapper.scale
            let gapLeftX = originXPt + Double(bestX)
            let gapTopY = originYPt + Double(bestY)
            let gapCenterX = gapLeftX + Double(boxSize) * 0.5
            let gapCenterY = gapTopY + Double(boxSize) * 0.5

            return [
                "x": round(gapCenterX * 10.0) / 10.0,
                "y": round(gapCenterY * 10.0) / 10.0,
                "gapLeftX": round(gapLeftX * 10.0) / 10.0,
                "gapTopY": round(gapTopY * 10.0) / 10.0,
                "boxWidth": boxSize,
                "boxHeight": boxSize,
                "regionOriginX": round(originXPt * 10.0) / 10.0,
                "offsetFromRegionLeft": bestX,
                "score": round(Double(bestScore) * 100.0) / 100.0,
                "confidence": round(rawConf * 1000.0) / 1000.0
            ]
        }
    }
}
