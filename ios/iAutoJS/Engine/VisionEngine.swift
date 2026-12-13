//
//  VisionEngine.swift
//  iAutoJS 混合视觉兜底引擎：Apple Vision 硬件加速 OCR + 内存级 RGBA 高速取色与多点找色
//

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

/// 标准化的 RGBA8888 屏幕像素快照（屏蔽不同机型 Wide-Gamut / BGRA 字节序差异）
final class ScreenPixelBuffer {
    let widthPx: Int
    let heightPx: Int
    let scale: Double
    private let pixels: [UInt8]

    init?(cgImage: CGImage, scale: Double) {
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
        self.scale = scale > 0 ? scale : 1.0
        self.pixels = buf
    }

    @inline(__always)
    func rgbAtPixel(px: Int, py: Int) -> (Int, Int, Int)? {
        guard px >= 0, py >= 0, px < widthPx, py < heightPx else { return nil }
        let idx = (py * widthPx + px) * 4
        return (Int(pixels[idx]), Int(pixels[idx + 1]), Int(pixels[idx + 2]))
    }

    func rgbAtPt(x: Double, y: Double) -> (Int, Int, Int)? {
        let px = Int((x * scale).rounded())
        let py = Int((y * scale).rounded())
        return rgbAtPixel(px: px, py: py)
    }
}

/// 视觉识别与图色引擎
enum VisionEngine {
    /// 可动态调整的 OCR 语言列表（针对英文区 TikTok 设为 ["en-US"] 可在 6sP/7 上显著提速并省内存）
    static var recognitionLanguages: [String] = ["en-US", "zh-Hans", "zh-Hant"]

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

    /// 获取当前屏幕 CGImage 与缩放倍率（直接走进程内 XCUIScreen 内存截屏）
    static func captureScreenCGImage() -> (CGImage, CoordinateMapper)? {
        let mapper = CoordinateMapper.current()
        guard let uiImage = SelfRunnerBridge.captureScreenshotImage(),
              let cg = uiImage.cgImage else {
            return nil
        }
        // 用实际截图像素宽度反推真实 scale，防止横竖屏或缩放模式误差
        let realScale = mapper.screenWidthPt > 0 ? (Double(cg.width) / mapper.screenWidthPt) : mapper.scale
        let adjustedMapper = CoordinateMapper(
            screenWidthPt: mapper.screenWidthPt,
            screenHeightPt: mapper.screenHeightPt,
            scale: realScale > 0 ? realScale : mapper.scale
        )
        return (cg, adjustedMapper)
    }

    /// 执行 Apple Vision OCR（支持全屏或指定逻辑矩形裁剪，包裹 autoreleasepool 保护 2GB 内存老机型）
    static func recognizeText(regionPt: NodeRect? = nil) -> [OCRResultItem] {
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

                // Vision boundingBox 原点在左下角，需转换为左上角屏幕逻辑坐标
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
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = Self.recognitionLanguages

        let handler = VNImageRequestHandler(cgImage: targetCG, options: [:])
        do {
            try handler.perform([request])
        } catch {
            LogStore.shared.error("执行 VNImageRequestHandler 失败: \(error.localizedDescription)")
        }

        // 按从上到下、从左到右排序
        items.sort {
            if abs($0.bounds.centerY - $1.bounds.centerY) > 8.0 {
                return $0.bounds.centerY < $1.bounds.centerY
            }
            return $0.bounds.centerX < $1.bounds.centerX
        }
        return items
        } // autoreleasepool
    }

    /// 获取逻辑点 (x, y) 处的 "#RRGGBB" 颜色
    static func getColorAtPt(x: Double, y: Double) -> String {
        autoreleasepool {
        guard let (cg, mapper) = captureScreenCGImage(),
              let buf = ScreenPixelBuffer(cgImage: cg, scale: mapper.scale),
              let (r, g, b) = buf.rgbAtPt(x: x, y: y) else {
            return ""
        }
        return formatHexColor(r: r, g: g, b: b)
        }
    }

    /// 比对指定逻辑点颜色
    static func matchColorAtPt(x: Double, y: Double, hex: String, similarity: Double = 0.92) -> Bool {
        autoreleasepool {
        guard let target = parseHexColor(hex),
              let (cg, mapper) = captureScreenCGImage(),
              let buf = ScreenPixelBuffer(cgImage: cg, scale: mapper.scale),
              let actual = buf.rgbAtPt(x: x, y: y) else {
            return false
        }
        let sim = min(max(similarity, 0.5), 1.0)
        let tol = Int(((1.0 - sim) * 255.0).rounded())
        return colorMatches(actual, target, tolerance: tol)
        }
    }

    /// 多点找色（兼容单点找色：offsets 传空数组即可）
    static func findMultiColor(
        firstHex: String,
        offsetsPt: [(Double, Double, String)],
        regionPt: NodeRect? = nil,
        similarity: Double = 0.92,
        stepPt: Int = 2
    ) -> CGPoint? {
        autoreleasepool {
        guard let firstRGB = parseHexColor(firstHex) else { return nil }
        var parsedOffsets: [(Int, Int, (Int, Int, Int))] = []

        guard let (cg, mapper) = captureScreenCGImage(),
              let buf = ScreenPixelBuffer(cgImage: cg, scale: mapper.scale) else {
            return nil
        }

        for (dxPt, dyPt, hex) in offsetsPt {
            guard let rgb = parseHexColor(hex) else { return nil }
            let dxPx = Int((dxPt * buf.scale).rounded())
            let dyPx = Int((dyPt * buf.scale).rounded())
            parsedOffsets.append((dxPx, dyPx, rgb))
        }

        let sim = min(max(similarity, 0.5), 1.0)
        let tol = Int(((1.0 - sim) * 255.0).rounded())
        let stepPx = max(1, Int((Double(max(1, stepPt)) * buf.scale).rounded()))

        var minX = 0, minY = 0, maxX = buf.widthPx - 1, maxY = buf.heightPx - 1
        if let r = regionPt, !r.isEmpty {
            minX = max(0, Int((r.x * buf.scale).rounded()))
            minY = max(0, Int((r.y * buf.scale).rounded()))
            maxX = min(buf.widthPx - 1, Int(((r.x + r.width) * buf.scale).rounded()))
            maxY = min(buf.heightPx - 1, Int(((r.y + r.height) * buf.scale).rounded()))
        }
        guard minX <= maxX, minY <= maxY else { return nil }

        var py = minY
        while py <= maxY {
            var px = minX
            while px <= maxX {
                if let c0 = buf.rgbAtPixel(px: px, py: py),
                   colorMatches(c0, firstRGB, tolerance: tol) {
                    var allHit = true
                    for (dx, dy, expectedRGB) in parsedOffsets {
                        guard let cn = buf.rgbAtPixel(px: px + dx, py: py + dy),
                              colorMatches(cn, expectedRGB, tolerance: tol) else {
                            allHit = false
                            break
                        }
                    }
                    if allHit {
                        return CGPoint(x: Double(px) / buf.scale, y: Double(py) / buf.scale)
                    }
                }
                px += stepPx
            }
            py += stepPx
        }
        return nil
        } // autoreleasepool
    }
}
