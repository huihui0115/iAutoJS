//
//  VisionEngine.swift
//  iAutoJS v0.4.0 混合视觉高速引擎：
//  1. 纯 Accelerate (vDSP SIMD) 零体积毫秒级跨分辨率 + Alpha 遮罩两级金字塔找小图 (Template Matching)
//  2. Apple Vision 硬件加速 OCR（支持 fast/accurate 双档位与彩色字体二值化提取）
//  3. 局部裁剪零浪费 4 字节单点取色 & 多点找色
//  4. 90ms 动作感知截屏微缓存 + withSnapshot 作用域锁帧共享
//

import Accelerate
import CoreGraphics
import Foundation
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

    init?(cgImage: CGImage, scale: Double, offsetXPx: Int = 0, offsetYPx: Int = 0) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }

        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: h * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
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

private final class PreparedTemplateFeature {
    let width: Int
    let height: Int
    let validCount: Int
    let isFullyOpaque: Bool
    let spans: [TemplateRowSpan]
    let zeroMeanValues: [Float]
    let meanLuma: Float
    let energy: Float

    init(
        width: Int,
        height: Int,
        validCount: Int,
        isFullyOpaque: Bool,
        spans: [TemplateRowSpan],
        zeroMeanValues: [Float],
        meanLuma: Float,
        energy: Float
    ) {
        self.width = width
        self.height = height
        self.validCount = validCount
        self.isFullyOpaque = isFullyOpaque
        self.spans = spans
        self.zeroMeanValues = zeroMeanValues
        self.meanLuma = meanLuma
        self.energy = energy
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

    /// 解析模板文件（支持 data:image base64、Documents/data/、Documents/data/templates/、Documents/scripts/）
    private func loadTemplateBundle(templateRef: String) -> (key: String, bundle: CachedTemplateBundle)? {
        let trimmed = templateRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. 支持内联 Base64 模板图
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
                let key = "b64_\(trimmed.prefix(48))_\(data.count)"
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

        var roots: [URL] = []
        if let pkgImgDir = VisionEngine.activePackageImagesDirectory {
            // 支持已安装加密包 (Documents/packages/<code>/images) 与 VS Code 局域网直发调试工程 (Library/Caches/iauto_dev_debug/images)
            roots.append(pkgImgDir)
            roots.append(pkgImgDir.deletingLastPathComponent())
        }
        // 仅开放公共数据与模板目录，绝不将整个 Documents 根目录暴露，防止跨包探测已安装商业加密包的小图
        roots.append(contentsOf: [dataRoot, tplRoot, scriptsRoot])

        for root in roots {
            let rootStd = root.standardizedFileURL.path
            let rootPrefix = rootStd.hasSuffix("/") ? rootStd : (rootStd + "/")
            for candidate in names {
                let target = root.appendingPathComponent(candidate).standardizedFileURL
                if target.path.hasPrefix(rootPrefix) && fm.fileExists(atPath: target.path) {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue {
                        return target
                    }
                }
            }
        }
        return nil
    }

    /// 使用 CGContext + vDSP 硬件缩放图像为单通道亮度平面 [Float] (0~255) 及 Alpha [UInt8]
    private static func rasterizeLumaPlane(
        cgImage: CGImage,
        targetW: Int,
        targetH: Int,
        needAlpha: Bool
    ) -> (luma: [Float], alpha: [UInt8])? {
        guard targetW >= 2, targetH >= 2 else { return nil }
        let count = targetW * targetH
        let bytesPerRow = targetW * 4
        var rgba = [UInt8](repeating: 0, count: count * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        // 使用 non-premultiplied 或 premultipliedLast：对于 CGContext 仅支持 premultipliedLast / noneSkipLast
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

        rgba.withUnsafeBufferPointer { src in
            luma.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                var idx4 = 0
                if needAlpha {
                    for i in 0..<count {
                        let a = sBase[idx4 + 3]
                        alpha[i] = a
                        if a > 0 {
                            // 还原预乘亮度分量，确保半透明边缘亮度准确
                            let invA = 255.0 / Float(a)
                            let r = Float(sBase[idx4]) * invA
                            let g = Float(sBase[idx4 + 1]) * invA
                            let b = Float(sBase[idx4 + 2]) * invA
                            dBase[i] = 0.299 * r + 0.587 * g + 0.114 * b
                        } else {
                            dBase[i] = 0
                        }
                        idx4 += 4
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
        return (luma, alpha)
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

        guard let (luma, alpha) = Self.rasterizeLumaPlane(
            cgImage: cgImage,
            targetW: targetW,
            targetH: targetH,
            needAlpha: true
        ) else { return nil }

        var spans: [TemplateRowSpan] = []
        var validValues: [Float] = []
        validValues.reserveCapacity(targetW * targetH)
        var opaqueCount = 0

        for y in 0..<targetH {
            let rowBase = y * targetW
            var x = 0
            while x < targetW {
                while x < targetW && alpha[rowBase + x] < 160 {
                    x += 1
                }
                guard x < targetW else { break }
                let startX = x
                let flatOff = validValues.count
                while x < targetW && alpha[rowBase + x] >= 160 {
                    validValues.append(luma[rowBase + x])
                    opaqueCount += 1
                    x += 1
                }
                spans.append(TemplateRowSpan(
                    dy: y,
                    startX: startX,
                    length: x - startX,
                    flatOffset: flatOff
                ))
            }
        }

        // 若整张模板几乎全透明，退化为按全像素无遮罩处理
        if opaqueCount < 8 {
            spans.removeAll()
            validValues = luma
            opaqueCount = targetW * targetH
            for y in 0..<targetH {
                spans.append(TemplateRowSpan(dy: y, startX: 0, length: targetW, flatOffset: y * targetW))
            }
        }

        let isFullyOpaque = (opaqueCount == targetW * targetH)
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
            spans: spans,
            zeroMeanValues: zeroMean,
            meanLuma: meanT,
            energy: energyT
        )

        cacheLock.lock()
        bundleCache[cacheKey]?.preparedBySize[sizeKey] = feat
        cacheLock.unlock()
        return feat
    }

    /// 计算单个候选位置 (ox, oy) 的 Masked ZNCC 相似度分数 (0.0 ~ 1.0)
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
        // 纯色平坦模板退化为亮度均值接近度匹配
        if feature.energy < 1.0 {
            let diff = abs(meanS - feature.meanLuma)
            return max(0.0, 1.0 - diff / 128.0)
        }

        let varS = max(0.0, sumS2 - (sumS * sumS) / countF)
        if varS < 1.0 {
            return 0.0
        }
        let denom = sqrtf(varS * feature.energy)
        guard denom > 1e-5 else { return 0.0 }
        let zncc = dot / denom
        // 拒绝明暗反转或均值差距过大 (>95 灰阶) 的伪纹理误匹配
        if zncc <= 0 || abs(meanS - feature.meanLuma) > 95.0 {
            return 0.0
        }
        return min(1.0, zncc)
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

        // 确定屏幕搜索 ROI (裁剪到感兴趣区域可进一步提速 3~10 倍)
        let fullPtRect = CGRect(x: 0, y: 0, width: mapper.screenWidthPt, height: mapper.screenHeightPt)
        var roiPt = fullPtRect
        var targetScreenCG = screenCG
        if let reg = regionPt, !reg.isEmpty {
            let reqRect = CGRect(x: reg.x, y: reg.y, width: reg.width, height: reg.height).intersection(fullPtRect)
            if reqRect.width >= 6 && reqRect.height >= 6 {
                let cropPx = CGRect(
                    x: (reqRect.minX * mapper.scale).rounded(.down),
                    y: (reqRect.minY * mapper.scale).rounded(.down),
                    width: (reqRect.width * mapper.scale).rounded(.up),
                    height: (reqRect.height * mapper.scale).rounded(.up)
                ).intersection(CGRect(x: 0, y: 0, width: screenCG.width, height: screenCG.height))
                if cropPx.width >= 6, cropPx.height >= 6, let cropped = screenCG.cropping(to: cropPx) {
                    targetScreenCG = cropped
                    roiPt = CGRect(
                        x: Double(cropPx.minX) / mapper.scale,
                        y: Double(cropPx.minY) / mapper.scale,
                        width: Double(cropPx.width) / mapper.scale,
                        height: Double(cropPx.height) / mapper.scale
                    )
                }
            }
        }

        let sw1x = max(4, Int(roiPt.width.rounded()))
        let sh1x = max(4, Int(roiPt.height.rounded()))
        let swHalf = max(2, sw1x / 2)
        let shHalf = max(2, sh1x / 2)

        let screen1x: [Float]
        let screenHalf: [Float]?
        if targetScreenCG === screenCG,
           let cachedPlanes = VisionEngine.readOrBuildFullScreenPyramid(
               for: screenCG,
               sw1x: sw1x,
               sh1x: sh1x,
               swHalf: swHalf,
               shHalf: shHalf,
               rasterizer: { cg, w, h in Self.rasterizeLumaPlane(cgImage: cg, targetW: w, targetH: h, needAlpha: false)?.luma }
           ) {
            screen1x = cachedPlanes.luma1x
            screenHalf = cachedPlanes.lumaHalf
        } else {
            guard let (l1x, _) = Self.rasterizeLumaPlane(
                cgImage: targetScreenCG,
                targetW: sw1x,
                targetH: sh1x,
                needAlpha: false
            ) else { return [] }
            screen1x = l1x
            screenHalf = (swHalf >= 8 && shHalf >= 8)
                ? Self.rasterizeLumaPlane(cgImage: targetScreenCG, targetW: swHalf, targetH: shHalf, needAlpha: false)?.luma
                : nil
        }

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

            let usePyramid = (tw1x >= 14 && th1x >= 14 && screenHalf != nil)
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
                            let gx = Double(roiPt.minX) + Double(bestX)
                            let gy = Double(roiPt.minY) + Double(bestY)
                            let wPt = Double(tw1x)
                            let hPt = Double(th1x)
                            rawHits.append(ImageMatchItem(
                                x: gx,
                                y: gy,
                                width: wPt,
                                height: hPt,
                                centerX: gx + wPt * 0.5,
                                centerY: gy + hPt * 0.5,
                                score: Double(bestS),
                                scale: scaleFactor
                            ))
                        }
                    }
                }
            } else {
                // 超小图标 (<14pt) 直接在 1x 逻辑平面精确扫描
                let limitX = sw1x - tw1x
                let limitY = sh1x - th1x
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
                                let gx = Double(roiPt.minX) + Double(fx)
                                let gy = Double(roiPt.minY) + Double(fy)
                                let wPt = Double(tw1x)
                                let hPt = Double(th1x)
                                rawHits.append(ImageMatchItem(
                                    x: gx,
                                    y: gy,
                                    width: wPt,
                                    height: hPt,
                                    centerX: gx + wPt * 0.5,
                                    centerY: gy + hPt * 0.5,
                                    score: Double(sc),
                                    scale: scaleFactor
                                ))
                            }
                        }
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

enum VisionEngine {
    private static let configLock = NSLock()
    private static var _recognitionLanguages: [String] = ["en-US", "zh-Hans", "zh-Hant"]
    /// A9/A10 (2GB RAM) 老机型默认或可手动切为 fast 模式，OCR 提速 3~4 倍
    private static var _fastOCRMode: Bool = DeviceMetricsCache.shared.snapshot.isLowMemoryDevice
    private static var _activePackageImagesDir: URL?

    static var activePackageImagesDirectory: URL? {
        get {
            configLock.lock()
            defer { configLock.unlock() }
            return _activePackageImagesDir
        }
        set {
            configLock.lock()
            _activePackageImagesDir = newValue
            configLock.unlock()
            AccelerateTemplateMatcher.shared.clearCache()
        }
    }

    private static var cachedScreenCG: CGImage?
    private static var cachedMapper: CoordinateMapper?
    private static var cachedScreenTime: TimeInterval = 0
    private static var cachedPyramidKey: String = ""
    private static var cachedFullLuma1x: [Float]?
    private static var cachedFullLumaHalf: [Float]?
    private static var threadScreenLocks: [ObjectIdentifier: Int] = [:]
    private static let microScreenTTL: TimeInterval = 0.090
    private static var memoryHookRegistered: Bool = false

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

    // MARK: - withSnapshot 锁帧与 90ms 动作感知微缓存控制

    static func lockScreenSnapshot() {
        ensureMemoryHookRegistered()
        let tid = ObjectIdentifier(Thread.current)
        configLock.lock()
        threadScreenLocks[tid, default: 0] += 1
        configLock.unlock()
    }

    static func unlockScreenSnapshot() {
        let tid = ObjectIdentifier(Thread.current)
        configLock.lock()
        if let cur = threadScreenLocks[tid] {
            if cur <= 1 {
                threadScreenLocks.removeValue(forKey: tid)
            } else {
                threadScreenLocks[tid] = cur - 1
            }
        }
        if threadScreenLocks.isEmpty {
            clearScreenFrameLocked()
        }
        configLock.unlock()
    }

    static func resetAllScreenLocks() {
        configLock.lock()
        threadScreenLocks.removeAll()
        clearScreenFrameLocked()
        configLock.unlock()
    }

    /// 任何点击/滑动/输入动作发生时立即丢弃截屏微缓存
    static func invalidateLiveCachesOnAction() {
        configLock.lock()
        clearScreenFrameLocked()
        configLock.unlock()
    }

    static func clearCaches() {
        configLock.lock()
        if threadScreenLocks.isEmpty {
            clearScreenFrameLocked()
        }
        configLock.unlock()
        AccelerateTemplateMatcher.shared.clearCache()
    }

    /// 解析 "#RRGGBB" / "0xRRGGBB" / "RRGGBB" 为 (R, G, B)
    static func parseHexColor(_ hex: String) -> (Int, Int, Int)? {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") {
            clean.removeFirst()
        } else if clean.lowercased().hasPrefix("0x") {
            clean.removeFirst(2)
        }
        guard clean.count == 6, let val = Int(clean, radix: 16) else { return nil }
        return ((val >> 16) & 0xFF, (val >> 8) & 0xFF, val & 0xFF)
    }

    static func formatHexColor(r: Int, g: Int, b: Int) -> String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    @inline(__always)
    private static func colorMatches(_ c1: (Int, Int, Int), _ c2: (Int, Int, Int), tolerance: Int) -> Bool {
        abs(c1.0 - c2.0) <= tolerance &&
        abs(c1.1 - c2.1) <= tolerance &&
        abs(c1.2 - c2.2) <= tolerance
    }

    /// 获取当前屏幕 CGImage 与缩放倍率（带 90ms 微缓存与 withSnapshot 锁帧复用）
    static func captureScreenCGImage(bypassCache: Bool = false) -> (CGImage, CoordinateMapper)? {
        ensureMemoryHookRegistered()
        if !bypassCache {
            let tid = ObjectIdentifier(Thread.current)
            configLock.lock()
            if let cg = cachedScreenCG, let mp = cachedMapper {
                let locked = (threadScreenLocks[tid] ?? 0) > 0
                let age = ProcessInfo.processInfo.systemUptime - cachedScreenTime
                if locked || (age >= 0 && age <= microScreenTTL) {
                    configLock.unlock()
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
        let realScale = mapper.screenWidthPt > 0 ? (Double(cg.width) / mapper.screenWidthPt) : mapper.scale
        let adjustedMapper = CoordinateMapper(
            screenWidthPt: mapper.screenWidthPt,
            screenHeightPt: mapper.screenHeightPt,
            scale: realScale > 0 ? realScale : mapper.scale
        )

        configLock.lock()
        cachedScreenCG = cg
        cachedMapper = adjustedMapper
        cachedScreenTime = ProcessInfo.processInfo.systemUptime
        cachedPyramidKey = ""
        cachedFullLuma1x = nil
        cachedFullLumaHalf = nil
        configLock.unlock()

        return (cg, adjustedMapper)
    }

    // MARK: - 颜色滤镜二值化预处理（提取复杂视频背景上的指定颜色文字）

    private static func binarizeCGImageByColor(_ cgImage: CGImage, targetRGB: (Int, Int, Int), tolerance: Int) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 4, h >= 4 else { return nil }
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 255, count: h * bytesPerRow)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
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
                let hit = abs(r - targetRGB.0) <= tol && abs(g - targetRGB.1) <= tol && abs(b - targetRGB.2) <= tol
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

        if let region = regionPt, !region.isEmpty {
            let cropPx = CGRect(
                x: region.x * mapper.scale,
                y: region.y * mapper.scale,
                width: region.width * mapper.scale,
                height: region.height * mapper.scale
            ).intersection(fullBoundsPx).integral

            if cropPx.width >= 4, cropPx.height >= 4, let cropped = fullCG.cropping(to: cropPx) {
                targetCG = cropped
                basePt = NodeRect(
                    x: Double(cropPx.minX) / mapper.scale,
                    y: Double(cropPx.minY) / mapper.scale,
                    width: Double(cropPx.width) / mapper.scale,
                    height: Double(cropPx.height) / mapper.scale
                )
            }
        }

        if let hex = colorFilterHex, !hex.isEmpty, let rgb = parseHexColor(hex),
           let binarized = binarizeCGImageByColor(targetCG, targetRGB: rgb, tolerance: colorTolerance) {
            targetCG = binarized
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

        if let region = regionPt, !region.isEmpty {
            let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
            let cropPx = CGRect(
                x: (region.x * mapper.scale).rounded(),
                y: (region.y * mapper.scale).rounded(),
                width: (region.width * mapper.scale).rounded(),
                height: (region.height * mapper.scale).rounded()
            ).intersection(fullBoundsPx)
            if cropPx.width >= 2, cropPx.height >= 2, let cropped = fullCG.cropping(to: cropPx) {
                targetCG = cropped
                actualWidthPt = Double(cropped.width) / mapper.scale
                actualHeightPt = Double(cropped.height) / mapper.scale
            }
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

    // MARK: - 4 字节零浪费单点取色与局部裁剪高速多点找色

    /// 获取逻辑点 (x, y) 处的 "#RRGGBB" 颜色（仅裁剪解码 1x1 = 4 字节，零全屏内存分配）
    static func getColorAtPt(x: Double, y: Double) -> String {
        autoreleasepool {
        guard let (cg, mapper) = captureScreenCGImage() else { return "" }
        let px = Int((x * mapper.scale).rounded())
        let py = Int((y * mapper.scale).rounded())
        guard px >= 0, py >= 0, px < cg.width, py < cg.height,
              let onePxCG = cg.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)),
              let buf = ScreenPixelBuffer(cgImage: onePxCG, scale: mapper.scale),
              let (r, g, b) = buf.rgbAtLocalPixel(lx: 0, ly: 0) else {
            return ""
        }
        return formatHexColor(r: r, g: g, b: b)
        }
    }

    /// 比对指定逻辑点颜色（仅解码 1x1 像素）
    static func matchColorAtPt(x: Double, y: Double, hex: String, similarity: Double = 0.92) -> Bool {
        autoreleasepool {
        guard let target = parseHexColor(hex),
              let (cg, mapper) = captureScreenCGImage() else {
            return false
        }
        let px = Int((x * mapper.scale).rounded())
        let py = Int((y * mapper.scale).rounded())
        guard px >= 0, py >= 0, px < cg.width, py < cg.height,
              let onePxCG = cg.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)),
              let buf = ScreenPixelBuffer(cgImage: onePxCG, scale: mapper.scale),
              let actual = buf.rgbAtLocalPixel(lx: 0, ly: 0) else {
            return false
        }
        let sim = min(max(similarity, 0.5), 1.0)
        let tol = Int(((1.0 - sim) * 255.0).rounded())
        return colorMatches(actual, target, tolerance: tol)
        }
    }

    /// 多点找色（支持局部 ROI 预裁剪解码，大幅降低 2GB 老机型内存峰值）
    static func findMultiColor(
        firstHex: String,
        offsetsPt: [(Double, Double, String)],
        regionPt: NodeRect? = nil,
        similarity: Double = 0.92,
        stepPt: Int = 2
    ) -> CGPoint? {
        autoreleasepool {
        guard let firstRGB = parseHexColor(firstHex),
              let (cg, mapper) = captureScreenCGImage() else {
            return nil
        }

        var parsedOffsets: [(Int, Int, (Int, Int, Int))] = []
        var minOffX = 0, maxOffX = 0, minOffY = 0, maxOffY = 0
        for (dxPt, dyPt, hex) in offsetsPt {
            guard let rgb = parseHexColor(hex) else { return nil }
            let dxPx = Int((dxPt * mapper.scale).rounded())
            let dyPx = Int((dyPt * mapper.scale).rounded())
            parsedOffsets.append((dxPx, dyPx, rgb))
            minOffX = min(minOffX, dxPx)
            maxOffX = max(maxOffX, dxPx)
            minOffY = min(minOffY, dyPx)
            maxOffY = max(maxOffY, dyPx)
        }

        var minX = 0, minY = 0, maxX = cg.width - 1, maxY = cg.height - 1
        if let r = regionPt, !r.isEmpty {
            minX = max(0, Int((r.x * mapper.scale).rounded()))
            minY = max(0, Int((r.y * mapper.scale).rounded()))
            maxX = min(cg.width - 1, Int(((r.x + r.width) * mapper.scale).rounded()))
            maxY = min(cg.height - 1, Int(((r.y + r.height) * mapper.scale).rounded()))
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
        let stepPx = max(1, Int((Double(max(1, stepPt)) * mapper.scale).rounded()))

        var py = minY
        while py <= maxY {
            var px = minX
            while px <= maxX {
                if let c0 = buf.rgbAtGlobalPixel(px: px, py: py),
                   colorMatches(c0, firstRGB, tolerance: tol) {
                    var allHit = true
                    for (dx, dy, expectedRGB) in parsedOffsets {
                        guard let cn = buf.rgbAtGlobalPixel(px: px + dx, py: py + dy),
                              colorMatches(cn, expectedRGB, tolerance: tol) else {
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

    // MARK: - 原生二维码识别 (scanQRCode) 与防卡死画面感知指纹 (computeScreenVisualHash)

    static func scanQRCode(regionPt: NodeRect? = nil) -> String? {
        autoreleasepool {
        guard let (fullCG, mapper) = captureScreenCGImage() else { return nil }
        var targetCG = fullCG
        if let region = regionPt, !region.isEmpty {
            let fullBoundsPx = CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height)
            let cropPx = CGRect(
                x: region.x * mapper.scale,
                y: region.y * mapper.scale,
                width: region.width * mapper.scale,
                height: region.height * mapper.scale
            ).intersection(fullBoundsPx).integral
            if cropPx.width >= 8, cropPx.height >= 8, let cropped = fullCG.cropping(to: cropPx) {
                targetCG = cropped
            }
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
}
