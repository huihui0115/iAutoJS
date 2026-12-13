//
//  KeepAlivePiPManager.swift
//  iAutoJS 无声混音后台保活引擎 + AVPictureInPictureController 实时日志悬浮窗 (iOS 15.0 - 27.0)
//

import AVFoundation
import AVKit
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SwiftUI
import UIKit

/// 承载 AVSampleBufferDisplayLayer 的宿主 UIView（需挂载在视图层级中以支持唤起系统画中画）
final class PiPSampleBufferView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var sampleBufferLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable:next force_cast
        layer as! AVSampleBufferDisplayLayer
    }
}

/// 嵌入 SwiftUI 视图层级的隐藏画中画渲染宿主
struct PiPLayerHostRepresentable: UIViewRepresentable {
    let manager: KeepAlivePiPManager

    func makeUIView(context: Context) -> PiPSampleBufferView {
        let view = PiPSampleBufferView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.backgroundColor = .clear
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        manager.attachSampleBufferLayer(view.sampleBufferLayer)
        return view
    }

    func updateUIView(_ uiView: PiPSampleBufferView, context: Context) {}
}

/// 后台无声保活与画中画实时日志悬浮窗管理器
final class KeepAlivePiPManager: NSObject, ObservableObject {
    @Published private(set) var isBackgroundAudioActive: Bool = false
    @Published private(set) var isPiPActive: Bool = false
    @Published private(set) var isPiPSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    @Published var autoStartPiPOnBackground: Bool = true
    @Published private(set) var statusBanner: String = "待命"

    var onStopScriptRequested: (() -> Void)?
    var isScriptRunningProvider: (() -> Bool)?

    private var silentPlayer: AVAudioPlayer?
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var renderTimer: DispatchSourceTimer?
    private let renderQueue = DispatchQueue(label: "com.iautojs.pip.render", qos: .utility)

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    deinit {
        renderTimer?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 无声混音后台保活（不打断抖音/音乐，保障跨 App 脚本与 8900 Web 服务永不挂起）

    func setBackgroundAudioEnabled(_ enabled: Bool) {
        if enabled {
            startSilentAudio()
        } else {
            stopSilentAudio()
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            LogStore.shared.warn("配置后台保活 AVAudioSession 失败: \(error.localizedDescription)")
        }
    }

    private func startSilentAudio() {
        configureAudioSession()
        if let player = silentPlayer, player.isPlaying {
            DispatchQueue.main.async { self.isBackgroundAudioActive = true }
            return
        }
        let wavData = Self.makeSilentWAVData(sampleRate: 8000, durationSeconds: 1)
        do {
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            self.silentPlayer = player
            DispatchQueue.main.async { self.isBackgroundAudioActive = true }
            LogStore.shared.info("后台无声混音保活已开启（切出第三方 App 时脚本与 Web 服务保持满速运行）")
        } catch {
            LogStore.shared.error("启动无声后台保活播放器失败: \(error.localizedDescription)")
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
        DispatchQueue.main.async { self.isBackgroundAudioActive = false }
        LogStore.shared.info("后台无声保活已关闭")
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard isBackgroundAudioActive,
              let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        if type == .ended {
            configureAudioSession()
            silentPlayer?.play()
        }
    }

    /// 内存动态构造 16-bit 单声道全零静音 WAV，零外部资源文件
    private static func makeSilentWAVData(sampleRate: UInt32, durationSeconds: UInt32) -> Data {
        let numSamples = sampleRate * durationSeconds
        let bytesPerSample: UInt16 = 2
        let numChannels: UInt16 = 1
        let dataSize = numSamples * UInt32(bytesPerSample) * UInt32(numChannels)
        let riffChunkSize = 36 + dataSize
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bytesPerSample)
        let blockAlign = numChannels * bytesPerSample

        var data = Data(capacity: Int(44 + dataSize))
        data.append(contentsOf: "RIFF".utf8)
        data.append(littleEndianBytes(riffChunkSize))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(littleEndianBytes(UInt32(16)))
        data.append(littleEndianBytes(UInt16(1))) // PCM
        data.append(littleEndianBytes(numChannels))
        data.append(littleEndianBytes(sampleRate))
        data.append(littleEndianBytes(byteRate))
        data.append(littleEndianBytes(blockAlign))
        data.append(littleEndianBytes(UInt16(16))) // bitsPerSample
        data.append(contentsOf: "data".utf8)
        data.append(littleEndianBytes(dataSize))
        data.append(Data(count: Int(dataSize)))
        return data
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var le = value.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    // MARK: - 画中画 PiP 实时日志悬浮窗

    func updateStatusBanner(_ text: String) {
        DispatchQueue.main.async {
            self.statusBanner = text
        }
        enqueueCurrentFrame()
    }

    func attachSampleBufferLayer(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        displayLayer = layer
        layer.videoGravity = .resizeAspect

        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let tb = timebase {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
        }

        // 先送入首帧以激活 ContentSource
        enqueueCurrentFrame()

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        configureAudioSession()

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let ctrl = AVPictureInPictureController(contentSource: source)
        ctrl.delegate = self
        ctrl.canStartPictureInPictureAutomaticallyFromInline = autoStartPiPOnBackground
        // 隐藏快进/快退 15 秒按钮，仅保留播放/暂停按钮用于一键启停脚本
        ctrl.requiresLinearPlayback = true
        self.pipController = ctrl

        startRenderLoop()
    }

    func togglePiP() {
        guard let ctrl = pipController else {
            LogStore.shared.warn("当前设备或窗口尚未就绪画中画控制器")
            return
        }
        configureAudioSession()
        if !isBackgroundAudioActive {
            startSilentAudio()
        }
        ctrl.canStartPictureInPictureAutomaticallyFromInline = autoStartPiPOnBackground
        enqueueCurrentFrame()

        if ctrl.isPictureInPictureActive {
            ctrl.stopPictureInPicture()
        } else {
            ctrl.startPictureInPicture()
        }
    }

    private func startRenderLoop() {
        renderTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.75)
        timer.setEventHandler { [weak self] in
            self?.renderAndEnqueueOnQueue()
        }
        timer.resume()
        renderTimer = timer
    }

    private func enqueueCurrentFrame() {
        renderQueue.async { [weak self] in
            self?.renderAndEnqueueOnQueue()
        }
    }

    private func renderAndEnqueueOnQueue() {
        guard let layer = displayLayer else { return }
        let width = 560
        let height = 220

        let running = isScriptRunningProvider?() ?? false
        let banner = statusBanner
        let recentLogs = LogStore.shared.snapshot(limit: 4)

        guard let pixelBuffer = Self.drawDashboardPixelBuffer(
            width: width,
            height: height,
            isRunning: running,
            banner: banner,
            logs: recentLogs
        ),
        let sampleBuffer = Self.makeSampleBuffer(from: pixelBuffer) else {
            return
        }

        DispatchQueue.main.async {
            if layer.status == .failed {
                layer.flush()
            }
            layer.enqueue(sampleBuffer)
        }
    }

    private static func drawDashboardPixelBuffer(
        width: Int,
        height: Int,
        isRunning: Bool,
        banner: String,
        logs: [LogEntry]
    ) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pbOut
        )
        guard status == kCVReturnSuccess, let pb = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: baseAddr,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // 翻转坐标系为 UIKit 左上角原点以便绘制富文本
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        UIColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1.0).setFill()
        UIRectFill(fullRect)

        // 顶部状态栏背景
        let headerRect = CGRect(x: 0, y: 0, width: width, height: 42)
        (isRunning
            ? UIColor(red: 0.08, green: 0.32, blue: 0.18, alpha: 1.0)
            : UIColor(red: 0.11, green: 0.15, blue: 0.21, alpha: 1.0)).setFill()
        UIRectFill(headerRect)

        let dotColor = isRunning
            ? UIColor(red: 0.25, green: 0.85, blue: 0.42, alpha: 1.0)
            : UIColor(red: 0.55, green: 0.60, blue: 0.68, alpha: 1.0)
        dotColor.setFill()
        UIBezierPath(ovalIn: CGRect(x: 14, y: 14, width: 14, height: 14)).fill()

        let titleText = isRunning ? "iAutoJS 运行中 · \(banner)" : "iAutoJS 待命 · \(banner)"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: 17),
            .foregroundColor: UIColor.white
        ]
        (titleText as NSString).draw(in: CGRect(x: 36, y: 10, width: width - 150, height: 24), withAttributes: titleAttrs)

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let timeStr = fmt.string(from: Date())
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 14, weight: .medium),
            .foregroundColor: UIColor(white: 0.78, alpha: 1.0)
        ]
        (timeStr as NSString).draw(in: CGRect(x: width - 96, y: 12, width: 84, height: 22), withAttributes: timeAttrs)

        // 绘制最近 4 条实时日志
        var yOffset: CGFloat = 52
        if logs.isEmpty {
            let emptyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 15),
                .foregroundColor: UIColor(white: 0.55, alpha: 1.0)
            ]
            ("等待脚本输出实时日志（点击暂停按钮可紧急停止脚本）" as NSString)
                .draw(in: CGRect(x: 14, y: CGFloat(yOffset + 20), width: CGFloat(width - 28), height: 30), withAttributes: emptyAttrs)
        } else {
            for entry in logs {
                let color: UIColor
                switch entry.level {
                case "ERROR": color = UIColor(red: 0.98, green: 0.35, blue: 0.33, alpha: 1.0)
                case "WARN": color = UIColor(red: 0.92, green: 0.70, blue: 0.22, alpha: 1.0)
                case "JS": color = UIColor(red: 0.42, green: 0.75, blue: 1.0, alpha: 1.0)
                default: color = UIColor(white: 0.88, alpha: 1.0)
                }
                let line = "[\(entry.timestamp.prefix(8))] \(entry.message)"
                let lineAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 14.5, weight: .regular),
                    .foregroundColor: color
                ]
                (line as NSString).draw(
                    with: CGRect(x: 14, y: yOffset, width: CGFloat(width - 28), height: 36),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: lineAttrs,
                    context: nil
                )
                yOffset += 38
            }
        }
        return pb
    }

    private static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let desc = formatDesc else { return nil }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )
        var sampleOut: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleOut
        )
        guard sbStatus == noErr, let sb = sampleOut else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }
}

extension KeepAlivePiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isPiPActive = true }
        LogStore.shared.info("画中画实时日志悬浮窗已开启")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isPiPActive = false }
        LogStore.shared.info("画中画悬浮窗已收起")
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        LogStore.shared.warn("画中画启动失败: \(error.localizedDescription)")
    }
}

extension KeepAlivePiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        // 用户点击悬浮窗上的暂停按钮时，立即触发安全停止当前自动化脚本
        if !playing {
            onStopScriptRequested?()
        }
        pictureInPictureController.invalidatePlaybackState()
        enqueueCurrentFrame()
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        !(isScriptRunningProvider?() ?? false)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        enqueueCurrentFrame()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
