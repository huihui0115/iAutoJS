//
//  KeepAlivePiPManager.swift
//  iAutoJS v0.4.0 四重后台防杀引擎（针对 iPhone 7 / 2GB 老机型专项强化）+ 零空转画中画实时日志悬浮窗
//

import AVFoundation
import AVKit
import Combine
import CoreGraphics
import CoreLocation
import CoreMedia
import CoreText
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
        let view = PiPSampleBufferView(frame: CGRect(x: 0, y: 0, width: 44, height: 16))
        view.backgroundColor = .clear
        // 内部保持 alpha=1.0，透明度仅由 SwiftUI 外层单层控制，彻底杜绝 0.02x0.02 叠乘被系统判不可见导致 AVKit -1001
        view.alpha = 1.0
        view.isUserInteractionEnabled = false
        manager.attachSampleBufferLayer(view.sampleBufferLayer)
        return view
    }

    func updateUIView(_ uiView: PiPSampleBufferView, context: Context) {}
}

/// 四重后台防杀保活（8kHz 微幅混音 + 2.5s 断流自愈 + 零耗电粗略基站双保险 + 瞬态后台任务护盾）与零空转 PiP 管理器
final class KeepAlivePiPManager: NSObject, ObservableObject {
    @Published private(set) var isBackgroundAudioActive: Bool = false
    @Published private(set) var isLocationKeepAliveActive: Bool = false
    @Published private(set) var isPiPActive: Bool = false
    @Published private(set) var isPiPSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    /// 默认自动开启画中画悬浮窗，并在弹出后自动移至屏幕右侧中间缩小贴边（既全局防息屏+保活，又不遮挡 TikTok 画面）
    @Published var autoStartPiPOnBackground: Bool = (UserDefaults.standard.object(forKey: "iauto.pip.autostart") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoStartPiPOnBackground, forKey: "iauto.pip.autostart")
            pipController?.canStartPictureInPictureAutomaticallyFromInline = autoStartPiPOnBackground
            pipController?.invalidatePlaybackState()
            if autoStartPiPOnBackground && !isBackgroundAudioActive {
                setBackgroundAudioEnabled(true)
            }
        }
    }
    /// 画中画开启后自动通过底层驱动将其拖到屏幕右侧正中间并向右推藏缩小为侧边小把手
    @Published var autoStashPiPToRightMiddle: Bool = (UserDefaults.standard.object(forKey: "iauto.pip.autostash.right") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoStashPiPToRightMiddle, forKey: "iauto.pip.autostash.right")
            if autoStashPiPToRightMiddle && isPiPActive {
                scheduleAutoStashToRightMiddle()
            }
        }
    }
    @Published private(set) var statusBanner: String = "待命"
    /// 跨 App 运行脚本时连续按 2 下物理音量键毫秒级紧急刹停脚本（默认开启，防抢屏）
    @Published var volumeEmergencyStopEnabled: Bool = (UserDefaults.standard.object(forKey: "iauto.volume.emergency.stop") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(volumeEmergencyStopEnabled, forKey: "iauto.volume.emergency.stop")
        }
    }

    var onStopScriptRequested: (() -> Void)?
    var onVolumeEmergencyStopRequested: (() -> Void)?
    var isScriptRunningProvider: (() -> Bool)?

    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "com.iautojs.keepalive.audio", qos: .utility)
    private var audioWanted: Bool = false
    private var locationWanted: Bool = false
    private var hasLoggedLocationDeniedWarn: Bool = false
    private var isAppInForeground: Bool = true
    private var bannerSnapshot: String = "待命"
    private var silentPlayer: AVAudioPlayer?
    private var audioWatchdogTimer: DispatchSourceTimer?
    private var locationManager: CLLocationManager?
    private var transientBgTask: UIBackgroundTaskIdentifier = .invalid
    private var volumeObservation: NSKeyValueObservation?
    private var lastVolumePressUptime: TimeInterval = 0
    private var ignoreVolumeUntilUptime: TimeInterval = 0

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pendingAutoStartPiP: Bool = false
    private var lastPiPStartAttemptUptime: TimeInterval = 0
    private var renderTimer: DispatchSourceTimer?
    private let renderQueue = DispatchQueue(label: "com.iautojs.pip.render", qos: .utility)
    private var lastRenderedSignature: String = ""
    private var pixelBufferPool: CVPixelBufferPool?
    private var cachedFormatDesc: CMVideoFormatDescription?
    private var cachedFormatWidth: Int = 0
    private var cachedFormatHeight: Int = 0
    private var stashGeneration: UInt64 = 0

    private static let sharedTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    private static let sharedMinuteFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private static let sharedColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let sharedTitleFont: CTFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, 16.5, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 16.5, nil)
    private static let sharedMonoFont: CTFont = CTFontCreateWithName("Menlo-Regular" as CFString, 14.0, nil)
    private static let sharedWhiteCG = CGColor(colorSpace: sharedColorSpace, components: [1.0, 1.0, 1.0, 1.0])!
    private static let sharedSubGrayCG = CGColor(colorSpace: sharedColorSpace, components: [0.78, 0.78, 0.78, 1.0])!
    private static let sharedEmptyGrayCG = CGColor(colorSpace: sharedColorSpace, components: [0.58, 0.60, 0.65, 1.0])!

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidBecomeActive(_:)),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillResignActive(_:)),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        setupVolumeEmergencyStopObserver()
        MemoryAndDeviceMonitor.shared.registerCachePurgeHook { [weak self] in
            self?.purgePiPRenderCaches()
        }
    }

    private func purgePiPRenderCaches() {
        renderQueue.async { [weak self] in
            guard let self = self else { return }
            self.pixelBufferPool = nil
            self.cachedFormatDesc = nil
            self.cachedFormatWidth = 0
            self.cachedFormatHeight = 0
            self.lastRenderedSignature = ""
        }
    }

    deinit {
        volumeObservation?.invalidate()
        pipPossibleObservation?.invalidate()
        stopRenderLoop()
        audioWatchdogTimer?.cancel()
        endTransientBackgroundShield()
        NotificationCenter.default.removeObserver(self)
    }

    /// 供 muteDevice() 等合法调节音量 API 临时抑制“双击音量键急停”，避免脚本误停自己
    func suppressVolumeEmergencyStop(seconds: TimeInterval) {
        let clamped = max(0.2, min(15.0, seconds))
        let until = ProcessInfo.processInfo.systemUptime + clamped
        stateLock.lock()
        ignoreVolumeUntilUptime = max(ignoreVolumeUntilUptime, until)
        lastVolumePressUptime = 0
        stateLock.unlock()
    }

    private func setupVolumeEmergencyStopObserver() {
        let session = AVAudioSession.sharedInstance()
        volumeObservation = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let self = self,
                  self.volumeEmergencyStopEnabled,
                  let oldVal = change.oldValue,
                  let newVal = change.newValue,
                  abs(newVal - oldVal) >= 0.008 else {
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            self.stateLock.lock()
            let ignoreUntil = self.ignoreVolumeUntilUptime
            let prevPress = self.lastVolumePressUptime
            self.stateLock.unlock()
            if now < ignoreUntil {
                return
            }
            // 在 stateLock 外回调外部闭包，避免潜在锁顺序反转死锁
            guard self.isScriptRunningProvider?() == true else {
                self.stateLock.lock()
                self.lastVolumePressUptime = 0
                self.stateLock.unlock()
                return
            }
            self.stateLock.lock()
            if now < self.ignoreVolumeUntilUptime {
                self.stateLock.unlock()
                return
            }
            let delta = now - prevPress
            if prevPress > 0 && delta >= 0.04 && delta <= 1.45 {
                self.lastVolumePressUptime = 0
                self.ignoreVolumeUntilUptime = now + 1.0
                self.stateLock.unlock()
                LogStore.shared.warn("⛔ 检测到连续双击物理音量键，正在紧急刹停运行中脚本！")
                DispatchQueue.main.async { [weak self] in
                    if let cb = self?.onVolumeEmergencyStopRequested {
                        cb()
                    } else {
                        self?.onStopScriptRequested?()
                    }
                }
            } else {
                self.lastVolumePressUptime = now
                self.stateLock.unlock()
            }
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        // 插拔耳机或蓝牙断开引起系统自动恢复默认音量时屏蔽 1.5s，绝不误触发急停
        stateLock.lock()
        ignoreVolumeUntilUptime = max(ignoreVolumeUntilUptime, ProcessInfo.processInfo.systemUptime + 1.5)
        lastVolumePressUptime = 0
        stateLock.unlock()
    }

    // MARK: - 第一重 & 第三重：微幅无声混音 + 2.5s 自动巡检复活 + 瞬态后台接力护盾

    func setBackgroundAudioEnabled(_ enabled: Bool) {
        stateLock.lock()
        audioWanted = enabled
        stateLock.unlock()

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if enabled {
                self.startSilentAudioOnAudioQueue(rebuildPlayer: false)
                self.startAudioWatchdogOnAudioQueueIfNeeded()
            } else {
                self.stopAudioWatchdogOnAudioQueue()
                self.stopSilentAudioOnAudioQueue()
            }
        }
    }

    var isAudioKeepAliveEffective: Bool {
        stateLock.lock()
        let wanted = audioWanted
        stateLock.unlock()
        return isBackgroundAudioActive || wanted
    }

    var isLocationKeepAliveEffective: Bool {
        stateLock.lock()
        let wanted = locationWanted
        stateLock.unlock()
        return isLocationKeepAliveActive || wanted
    }

    private var isAudioWanted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return audioWanted
    }

    @discardableResult
    private func configureAudioSession(forPiP: Bool = false) -> Bool {
        let session = AVAudioSession.sharedInstance()
        stateLock.lock()
        ignoreVolumeUntilUptime = max(ignoreVolumeUntilUptime, ProcessInfo.processInfo.systemUptime + 0.8)
        let inForeground = isAppInForeground
        stateLock.unlock()

        // 苹果 AVKit 铁律：前台启动或维持画中画时需 .playback + .moviePlayback + 空 options；
        // 但一旦 App 已在后台且画中画未开启（或前台 TikTok 正在播放有声视频抢占独占通道），必须立即使用 [.mixWithOthers] 混音保活，否则后台 setActive 会报 CannotInterruptOthers 导致进程 22s 后被挂起断连！
        let wantExclusiveMovie = forPiP || isPiPActive || (autoStartPiPOnBackground && inForeground)
        if wantExclusiveMovie {
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true)
                return true
            } catch {
                // 若前台其它 App 正在独占发声导致无 mixWithOthers 激活失败，自动回退混音保活保住进程不死
            }
        }
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func startSilentAudioOnAudioQueue(rebuildPlayer: Bool) {
        _ = configureAudioSession()
        if rebuildPlayer {
            silentPlayer?.stop()
            silentPlayer = nil
        }
        if let player = silentPlayer {
            if !player.isPlaying {
                player.play()
            }
            if player.isPlaying {
                DispatchQueue.main.async { self.isBackgroundAudioActive = true }
                return
            }
        }

        // 8kHz 单声道 16-bit 微幅 (±1 LSB) 静音 WAV + volume 0.01，规避 iOS 15 mediaserverd 零能量音频休眠优化
        let wavData = Self.makeSubtleSilentWAVData(sampleRate: 8000, durationSeconds: 1)
        do {
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.01
            player.prepareToPlay()
            let ok = player.play()
            self.silentPlayer = player
            DispatchQueue.main.async { self.isBackgroundAudioActive = ok }
            if ok {
                LogStore.shared.info("后台防挂起混音保活已激活（支持跨 App 抢麦断流自动复活）")
            }
        } catch {
            LogStore.shared.error("启动无声后台保活播放器失败: \(error.localizedDescription)")
        }
    }

    private func stopSilentAudioOnAudioQueue() {
        silentPlayer?.stop()
        silentPlayer = nil
        endTransientBackgroundShield()
        DispatchQueue.main.async { self.isBackgroundAudioActive = false }
        LogStore.shared.info("后台无声保活已关闭")
    }

    /// 每 2.5 秒在串行 audioQueue 巡检音频播放状态：彻底消除与主线程并发访问 AVAudioPlayer 的 EXC_BAD_ACCESS
    private func startAudioWatchdogOnAudioQueueIfNeeded() {
        guard audioWatchdogTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isAudioWanted else { return }
            if self.silentPlayer?.isPlaying != true {
                if self.configureAudioSession() {
                    if self.silentPlayer == nil || self.silentPlayer?.play() != true {
                        self.startSilentAudioOnAudioQueue(rebuildPlayer: true)
                    }
                    if self.silentPlayer?.isPlaying == true {
                        self.endTransientBackgroundShield()
                        DispatchQueue.main.async { self.isBackgroundAudioActive = true }
                    }
                }
            }
        }
        timer.resume()
        audioWatchdogTimer = timer
    }

    private func stopAudioWatchdogOnAudioQueue() {
        audioWatchdogTimer?.cancel()
        audioWatchdogTimer = nil
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard isAudioWanted,
              let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        switch type {
        case .began:
            // 前台 App 独占抢占音频通道（如电话或录音）瞬间，立即开启后台瞬态护盾续命
            beginTransientBackgroundShield(reason: "AudioInterrupted")
        case .ended:
            audioQueue.async { [weak self] in
                guard let self = self, self.isAudioWanted else { return }
                _ = self.configureAudioSession()
                if self.silentPlayer == nil || self.silentPlayer?.play() != true {
                    self.startSilentAudioOnAudioQueue(rebuildPlayer: true)
                }
                if self.silentPlayer?.isPlaying == true {
                    self.endTransientBackgroundShield()
                    DispatchQueue.main.async { self.isBackgroundAudioActive = true }
                }
            }
        @unknown default:
            break
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        LogStore.shared.warn("检测到系统 mediaserverd 重置，正在自动重建后台保活音频通道与画中画管线...")
        if isAudioWanted {
            audioQueue.async { [weak self] in
                self?.startSilentAudioOnAudioQueue(rebuildPlayer: true)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let layer = self.displayLayer else { return }
            self.rebuildDisplayLayerPipelineOnMain(layer)
        }
    }

    @objc private func handleWillResignActive(_ notification: Notification) {
        stateLock.lock()
        isAppInForeground = false
        stateLock.unlock()
    }

    @objc private func handleDidBecomeActive(_ notification: Notification) {
        stateLock.lock()
        isAppInForeground = true
        stateLock.unlock()
    }

    @objc private func handleDidEnterBackground(_ notification: Notification) {
        stateLock.lock()
        isAppInForeground = false
        stateLock.unlock()
        guard isAudioWanted || (isScriptRunningProvider?() ?? false) else { return }
        beginTransientBackgroundShield(reason: "EnterBackgroundRelay")
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isAudioWanted && self.silentPlayer?.isPlaying != true {
                self.startSilentAudioOnAudioQueue(rebuildPlayer: false)
            }
        }
        // 退入后台 1.2s 后若画中画未处于活跃态（如 iOS 15 未弹出或用户手动关闭悬浮窗），自动切回 [.mixWithOthers] 无感混音模式，确保前台刷有声 TikTok 绝不打断后台 :8900 服务
        audioQueue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.isAudioWanted else { return }
            self.stateLock.lock()
            let bg = !self.isAppInForeground
            self.stateLock.unlock()
            if bg && !self.isPiPActive {
                _ = self.configureAudioSession(forPiP: false)
                if self.silentPlayer == nil || self.silentPlayer?.isPlaying != true {
                    self.startSilentAudioOnAudioQueue(rebuildPlayer: false)
                }
            }
        }
    }

    /// 开启安全限时（最长 22s 自动释放）的 UIApplication backgroundTask，绝不触发 0x8badf00d 看门狗
    private func beginTransientBackgroundShield(reason: String) {
        let startBlock = { [weak self] in
            guard let self = self else { return }
            self.endTransientBackgroundShield()
            let box = BgTaskHolder()
            let createdId = UIApplication.shared.beginBackgroundTask(withName: "iAutoJS-\(reason)") { [weak self] in
                if let self = self {
                    self.endTransientBackgroundShield()
                } else {
                    box.endIfValid()
                }
            }
            box.set(createdId)
            self.stateLock.lock()
            self.transientBgTask = createdId
            self.stateLock.unlock()
            if createdId != .invalid {
                DispatchQueue.main.asyncAfter(deadline: .now() + 22.0) { [weak self] in
                    guard let self = self else {
                        box.endIfValid()
                        return
                    }
                    self.stateLock.lock()
                    let match = (self.transientBgTask == createdId)
                    if match { self.transientBgTask = .invalid }
                    self.stateLock.unlock()
                    if match {
                        box.endIfValid()
                    }
                }
            }
        }
        if Thread.isMainThread {
            startBlock()
        } else {
            DispatchQueue.main.async(execute: startBlock)
        }
    }

    private func endTransientBackgroundShield() {
        stateLock.lock()
        let taskId = transientBgTask
        transientBgTask = .invalid
        stateLock.unlock()
        guard taskId != .invalid else { return }
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(taskId)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(taskId)
            }
        }
    }

    /// 内存构造 16-bit 单声道 ±1 LSB 极微底噪静音 WAV（人耳 0 分贝不可闻，但包含非零 PCM 采样防系统静音剔除）
    private static func makeSubtleSilentWAVData(sampleRate: UInt32, durationSeconds: UInt32) -> Data {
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

        var pcm = [Int16](repeating: 0, count: Int(numSamples))
        for i in stride(from: 0, to: Int(numSamples), by: 64) {
            pcm[i] = (i % 128 == 0) ? 1 : -1
        }
        pcm.withUnsafeBufferPointer { ptr in
            data.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(ptr.baseAddress)?.assumingMemoryBound(to: UInt8.self),
                count: Int(dataSize)
            ))
        }
        return data
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var le = value.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    // MARK: - 第二重：苹果 7 双保险 — 零 GPS 发热的 3km 粗略蜂窝基站定位保活（抵御前台直播/拍摄独占麦克风）

    func setLocationKeepAliveEnabled(_ enabled: Bool) {
        stateLock.lock()
        let wasWanted = locationWanted
        locationWanted = enabled
        stateLock.unlock()

        if !enabled && !wasWanted && !isLocationKeepAliveActive {
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if enabled {
                self.startCoarseLocationKeepAliveOnMain()
            } else {
                self.stopCoarseLocationKeepAliveOnMain()
            }
        }
    }

    private func startCoarseLocationKeepAliveOnMain() {
        let bgModes = Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String] ?? []
        guard bgModes.contains("location") else {
            LogStore.shared.warn("Info.plist 未声明 location 后台模式，已跳过辅助基站保活")
            return
        }

        let mgr: CLLocationManager
        if let existing = self.locationManager {
            mgr = existing
        } else {
            let created = CLLocationManager()
            created.delegate = self
            created.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            created.distanceFilter = 1000.0
            created.pausesLocationUpdatesAutomatically = false
            created.allowsBackgroundLocationUpdates = true
            created.showsBackgroundLocationIndicator = false
            self.locationManager = created
            mgr = created
        }

        let authStatus: CLAuthorizationStatus
        if #available(iOS 14.0, *) {
            authStatus = mgr.authorizationStatus
        } else {
            authStatus = CLLocationManager.authorizationStatus()
        }

        switch authStatus {
        case .notDetermined:
            mgr.requestAlwaysAuthorization()
            LogStore.shared.info("已请求后台基站辅助保活权限（选择『始终允许』可在 TikTok 独占麦克风时依然保持后台不死）")
        case .authorizedAlways, .authorizedWhenInUse:
            self.stateLock.lock()
            self.hasLoggedLocationDeniedWarn = false
            self.stateLock.unlock()
            mgr.startUpdatingLocation()
            self.isLocationKeepAliveActive = true
            LogStore.shared.info("苹果 7 双重保活已开启：3km 粗略基站保活生效（零 GPS 耗电）")
        default:
            self.stateLock.lock()
            self.locationWanted = false
            let shouldWarn = !self.hasLoggedLocationDeniedWarn
            self.hasLoggedLocationDeniedWarn = true
            self.stateLock.unlock()
            self.isLocationKeepAliveActive = false
            if shouldWarn {
                LogStore.shared.warn("位置权限未开启，仅使用无声混音单通道保活（可在系统设置中开启位置权限以启用双保险）")
            }
        }
    }

    private func stopCoarseLocationKeepAliveOnMain() {
        locationManager?.stopUpdatingLocation()
        isLocationKeepAliveActive = false
        LogStore.shared.info("辅助基站保活已关闭")
    }

    // MARK: - 第四重：零空转画中画 PiP 实时日志悬浮窗（未开启 PiP 时 0% CPU / 0 字节显存分配）

    func updateStatusBanner(_ text: String) {
        stateLock.lock()
        bannerSnapshot = text
        stateLock.unlock()
        DispatchQueue.main.async {
            self.statusBanner = text
            if self.isPiPActive {
                self.enqueueCurrentFrame(force: false)
            }
        }
    }

    func attachSampleBufferLayer(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        displayLayer = layer
        layer.videoGravity = .resizeAspect
        rebuildDisplayLayerPipelineOnMain(layer)
    }

    /// 配置或重建 AVSampleBufferDisplayLayer 的时间基、首帧与 AVPictureInPictureController（支持 mediaserverd 重置自愈）
    private func rebuildDisplayLayerPipelineOnMain(_ layer: AVSampleBufferDisplayLayer) {
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let tb = timebase {
            CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
        }

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        // 启动 PiP 管线前先同步配置为无 .mixWithOthers 的 moviePlayback 会话并确保保活开启
        _ = configureAudioSession(forPiP: true)
        if autoStartPiPOnBackground && !isBackgroundAudioActive {
            setBackgroundAudioEnabled(true)
        }

        // 先同步送入首帧再构造 PiP 控制器，保证 AVSampleBufferDisplayLayer 处于有效帧就绪态
        enqueueCurrentFrameSyncOnMain(force: true)

        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController?.delegate = nil

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let ctrl = AVPictureInPictureController(contentSource: source)
        ctrl.delegate = self
        ctrl.canStartPictureInPictureAutomaticallyFromInline = autoStartPiPOnBackground
        ctrl.requiresLinearPlayback = true
        self.pipController = ctrl

        // 监听 isPictureInPicturePossible KVO：就绪瞬间若有待启动请求则自动拉起，杜绝未就绪强调报错
        pipPossibleObservation = ctrl.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] observedCtrl, _ in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard observedCtrl.isPictureInPicturePossible,
                      self.pendingAutoStartPiP,
                      !observedCtrl.isPictureInPictureActive,
                      UIApplication.shared.applicationState == .active else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastPiPStartAttemptUptime >= 1.2 else { return }
                self.pendingAutoStartPiP = false
                self.lastPiPStartAttemptUptime = now
                _ = self.configureAudioSession(forPiP: true)
                self.enqueueCurrentFrameSyncOnMain(force: true)
                observedCtrl.invalidatePlaybackState()
                observedCtrl.startPictureInPicture()
            }
        }

        // 延迟补送第 2 帧采样以推进 AVPictureInPictureController.isPictureInPicturePossible 就绪态
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            guard let self = self else { return }
            self.enqueueCurrentFrameSyncOnMain(force: true)
            self.pipController?.invalidatePlaybackState()
        }
    }

    /// 预热画中画流并在驱动就绪或脚本启动前确保自动悬浮窗处于随时弹出状态
    func armAndTryAutoStartPiP(tryImmediateStart: Bool = true) {
        guard autoStartPiPOnBackground else { return }
        if !isBackgroundAudioActive {
            setBackgroundAudioEnabled(true)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let ctrl = self.pipController else { return }
            _ = self.configureAudioSession(forPiP: true)
            ctrl.canStartPictureInPictureAutomaticallyFromInline = self.autoStartPiPOnBackground
            self.enqueueCurrentFrameSyncOnMain(force: true)
            ctrl.invalidatePlaybackState()
            if tryImmediateStart && !ctrl.isPictureInPictureActive && UIApplication.shared.applicationState == .active {
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastPiPStartAttemptUptime >= 1.2 else { return }
                if ctrl.isPictureInPicturePossible {
                    self.pendingAutoStartPiP = false
                    self.lastPiPStartAttemptUptime = now
                    // 留 0.35s 让视图窗口层级与音频会话彻底进入稳态，杜绝冷启激活瞬间弹 PiP 报 -1002
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self = self,
                              let c = self.pipController,
                              !c.isPictureInPictureActive,
                              c.isPictureInPicturePossible,
                              UIApplication.shared.applicationState == .active else { return }
                        self.enqueueCurrentFrameSyncOnMain(force: true)
                        c.invalidatePlaybackState()
                        c.startPictureInPicture()
                    }
                } else {
                    // 等待 KVO isPictureInPicturePossible 变为 true 时自动启动（2.5s 内有效）
                    self.pendingAutoStartPiP = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        self?.pendingAutoStartPiP = false
                    }
                }
            }
        }
    }

    /// 调度底层驱动将已弹出的画中画悬浮窗拖动到屏幕右边正中间并自动缩小为侧边小把手
    func scheduleAutoStashToRightMiddle() {
        guard autoStashPiPToRightMiddle else { return }
        stateLock.lock()
        stashGeneration &+= 1
        let gen = stashGeneration
        stateLock.unlock()

        let attemptStash: (Int) -> Void = { [weak self] attempt in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillValid = (self.stashGeneration == gen)
            self.stateLock.unlock()
            // 脚本运行期间禁止自动推窗手势，防止与自动化触控争锁或干扰前台画面
            guard stillValid, self.isPiPActive, self.autoStashPiPToRightMiddle else { return }
            guard self.isScriptRunningProvider?() != true else { return }

            let res = SelfRunnerBridge.autoStashPictureInPictureToRightMiddle()
            let ok = (res["ok"] as? Bool) ?? false
            if ok {
                let already = (res["alreadyStashed"] as? Bool) ?? false
                if !already {
                    LogStore.shared.info("📌 已自动将悬浮窗移至屏幕右侧中间并缩小贴边隐藏")
                }
            } else if attempt == 1 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    let validRetry = (self.stashGeneration == gen)
                    self.stateLock.unlock()
                    guard validRetry, self.isPiPActive, self.autoStashPiPToRightMiddle else { return }
                    guard self.isScriptRunningProvider?() != true else { return }
                    let retryRes = SelfRunnerBridge.autoStashPictureInPictureToRightMiddle()
                    if (retryRes["ok"] as? Bool) == true && ((retryRes["alreadyStashed"] as? Bool) != true) {
                        LogStore.shared.info("📌 已自动将悬浮窗移至屏幕右侧中间并缩小贴边隐藏")
                    }
                }
            }
        }

        // 等待 0.65s 让 iOS 系统画中画弹出弹簧动画完全停稳后再执行推边手势
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.65) {
            attemptStash(1)
        }
    }

    func togglePiP() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let ctrl = self.pipController else {
                LogStore.shared.warn("当前设备或窗口尚未就绪画中画控制器")
                return
            }
            if ctrl.isPictureInPictureActive {
                self.pendingAutoStartPiP = false
                ctrl.stopPictureInPicture()
                return
            }
            _ = self.configureAudioSession(forPiP: true)
            if !self.isBackgroundAudioActive {
                self.setBackgroundAudioEnabled(true)
            }
            ctrl.canStartPictureInPictureAutomaticallyFromInline = self.autoStartPiPOnBackground
            self.enqueueCurrentFrameSyncOnMain(force: true)
            ctrl.invalidatePlaybackState()
            if ctrl.isPictureInPicturePossible {
                self.pendingAutoStartPiP = false
                ctrl.startPictureInPicture()
            } else {
                self.pendingAutoStartPiP = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self, let c = self.pipController, self.pendingAutoStartPiP else { return }
                    self.enqueueCurrentFrameSyncOnMain(force: true)
                    c.invalidatePlaybackState()
                    if c.isPictureInPicturePossible && !c.isPictureInPictureActive {
                        self.pendingAutoStartPiP = false
                        c.startPictureInPicture()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    if self?.pendingAutoStartPiP == true {
                        self?.pendingAutoStartPiP = false
                        LogStore.shared.warn("画中画尚未进入系统可弹出状态（请确认 iOS 设置 → 通用 → 画中画 已开启）")
                    }
                }
            }
        }
    }

    private func startRenderLoop() {
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            self?.renderAndEnqueueOnQueue(force: false)
        }
        stateLock.lock()
        renderTimer?.cancel()
        renderTimer = timer
        stateLock.unlock()
        timer.resume()
    }

    private func stopRenderLoop() {
        stateLock.lock()
        let old = renderTimer
        renderTimer = nil
        stateLock.unlock()
        old?.cancel()
        renderQueue.async { [weak self] in
            self?.pixelBufferPool = nil
            self?.lastRenderedSignature = ""
            // 注意：不再调用 layer.flush() 清空最后一帧，保留就绪帧确保下次随时秒启画中画
        }
    }

    private func enqueueCurrentFrame(force: Bool) {
        renderQueue.async { [weak self] in
            self?.renderAndEnqueueOnQueue(force: force)
        }
    }

    /// 同步生成并立即在主线程入队一帧画面（消除 startPictureInPicture 前两跳异步送帧竞态）
    private func enqueueCurrentFrameSyncOnMain(force: Bool) {
        guard let layer = displayLayer else { return }
        let sampleBuffer: CMSampleBuffer? = renderQueue.sync {
            self.buildSampleBufferOnRenderQueue(force: force)
        }
        guard let sb = sampleBuffer else { return }
        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(sb)
    }

    private func obtainReusablePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pixelBufferPool == nil {
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var poolOut: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &poolOut)
            pixelBufferPool = poolOut
        }
        if let pool = pixelBufferPool {
            var pb: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb = pb {
                return pb
            }
        }
        return nil
    }

    private func buildSampleBufferOnRenderQueue(force: Bool) -> CMSampleBuffer? {
        let width = 440
        let height = 160

        let running = isScriptRunningProvider?() ?? false
        stateLock.lock()
        let banner = bannerSnapshot
        stateLock.unlock()
        let recentLogs = LogStore.shared.snapshot(limit: 3)
        // 待命态按分钟刷新避免 24h 空转狂推数万帧膨胀显存；脚本运行中每秒刷新实时秒级时钟
        let nowDate = Date()
        let timeStr = running ? Self.sharedTimeFormatter.string(from: nowDate) : Self.sharedMinuteFormatter.string(from: nowDate)
        let lastSeq = recentLogs.last?.seq ?? 0
        let sig = "\(running)|\(banner)|\(lastSeq)|\(timeStr)"

        if !force && sig == lastRenderedSignature {
            return nil
        }
        lastRenderedSignature = sig

        return autoreleasepool {
            guard let pixelBuffer = Self.drawDashboardPixelBuffer(
                reusableBuffer: obtainReusablePixelBuffer(width: width, height: height),
                width: width,
                height: height,
                isRunning: running,
                banner: banner,
                timeStr: timeStr,
                logs: recentLogs
            ) else {
                return nil
            }
            return makeSampleBufferOnRenderQueue(from: pixelBuffer, width: width, height: height)
        }
    }

    private func renderAndEnqueueOnQueue(force: Bool) {
        guard let layer = displayLayer,
              let sampleBuffer = buildSampleBufferOnRenderQueue(force: force) else {
            return
        }
        DispatchQueue.main.async {
            // 仅当层处于失败态时才 flush，严禁在待命态每帧清空缓冲队列导致 PiP 启动失败！
            if layer.status == .failed {
                layer.flush()
            }
            layer.enqueue(sampleBuffer)
        }
    }

    /// 纯线程安全 CoreGraphics + CoreText 渲染（零 UIKit 非主线程 NSString.draw 调用，7x24h 开启 PiP 零崩溃 + 复用 CVPixelBufferPool）
    private static func drawCoreTextLine(
        _ text: String,
        in ctx: CGContext,
        x: CGFloat,
        topY: CGFloat,
        maxWidth: CGFloat,
        canvasHeight: CGFloat,
        font: CTFont,
        color: CGColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let fullLine = CTLineCreateWithAttributedString(attrStr)
        let truncToken = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
        let line = CTLineCreateTruncatedLine(fullLine, Double(maxWidth), .end, truncToken) ?? fullLine

        let ascent = CTFontGetAscent(font)
        let baselineY = canvasHeight - topY - ascent
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
    }

    private static func drawDashboardPixelBuffer(
        reusableBuffer: CVPixelBuffer?,
        width: Int,
        height: Int,
        isRunning: Bool,
        banner: String,
        timeStr: String,
        logs: [LogEntry]
    ) -> CVPixelBuffer? {
        let pb: CVPixelBuffer
        if let reused = reusableBuffer {
            pb = reused
        } else {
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
            guard status == kCVReturnSuccess, let created = pbOut else { return nil }
            pb = created
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = sharedColorSpace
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

        let ch = CGFloat(height)
        let cw = CGFloat(width)

        // 背景填充（注意 CoreGraphics 原点在左下角）
        ctx.setFillColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))

        // 顶部状态栏 (高 42)
        if isRunning {
            ctx.setFillColor(red: 0.08, green: 0.32, blue: 0.18, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.11, green: 0.15, blue: 0.21, alpha: 1.0)
        }
        ctx.fill(CGRect(x: 0, y: ch - 42, width: cw, height: 42))

        if isRunning {
            ctx.setFillColor(red: 0.25, green: 0.85, blue: 0.42, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.55, green: 0.60, blue: 0.68, alpha: 1.0)
        }
        ctx.fillEllipse(in: CGRect(x: 14, y: ch - 28, width: 14, height: 14))

        let titleFont = sharedTitleFont
        let monoFont = sharedMonoFont
        let whiteCG = sharedWhiteCG
        let subGrayCG = sharedSubGrayCG

        let titleText = isRunning ? "iAutoJS 运行中 · \(banner)" : "iAutoJS 待命 · \(banner)"
        drawCoreTextLine(titleText, in: ctx, x: 36, topY: 11, maxWidth: cw - 142, canvasHeight: ch, font: titleFont, color: whiteCG)
        drawCoreTextLine(timeStr, in: ctx, x: cw - 92, topY: 13, maxWidth: 82, canvasHeight: ch, font: monoFont, color: subGrayCG)

        var yOffset: CGFloat = 54
        if logs.isEmpty {
            let emptyCG = sharedEmptyGrayCG
            drawCoreTextLine(
                "等待脚本输出实时日志（点击暂停按钮可紧急停止脚本）",
                in: ctx,
                x: 14,
                topY: yOffset + 22,
                maxWidth: cw - 28,
                canvasHeight: ch,
                font: monoFont,
                color: emptyCG
            )
        } else {
            for entry in logs {
                let comps: [CGFloat]
                switch entry.level {
                case "ERROR": comps = [0.98, 0.35, 0.33, 1.0]
                case "WARN": comps = [0.92, 0.70, 0.22, 1.0]
                case "JS": comps = [0.42, 0.75, 1.0, 1.0]
                default: comps = [0.88, 0.88, 0.88, 1.0]
                }
                let lineCG = CGColor(colorSpace: colorSpace, components: comps)!
                let line = "[\(entry.timestamp.prefix(8))] \(entry.message)"
                drawCoreTextLine(line, in: ctx, x: 14, topY: yOffset, maxWidth: cw - 28, canvasHeight: ch, font: monoFont, color: lineCG)
                yOffset += 33
            }
        }
        return pb
    }

    /// 复用 CMVideoFormatDescription（仅在尺寸变化或内存清理后重建，消除高频渲染分配开销）
    private func makeSampleBufferOnRenderQueue(from pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> CMSampleBuffer? {
        let desc: CMVideoFormatDescription
        if let cached = cachedFormatDesc, cachedFormatWidth == width, cachedFormatHeight == height {
            desc = cached
        } else {
            var formatDesc: CMVideoFormatDescription?
            let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDesc
            )
            guard fmtStatus == noErr, let created = formatDesc else { return nil }
            cachedFormatDesc = created
            cachedFormatWidth = width
            cachedFormatHeight = height
            desc = created
        }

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

/// 线程安全的 UIBackgroundTaskIdentifier 持有器（消除异步过期回调对可变局部变量的竞态）
private final class BgTaskHolder {
    private let lock = NSLock()
    private var id: UIBackgroundTaskIdentifier = .invalid

    func set(_ newId: UIBackgroundTaskIdentifier) {
        lock.lock()
        id = newId
        lock.unlock()
    }

    func endIfValid() {
        lock.lock()
        let current = id
        id = .invalid
        lock.unlock()
        guard current != .invalid else { return }
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(current)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }
}

extension KeepAlivePiPManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        stateLock.lock()
        let wanted = locationWanted
        stateLock.unlock()
        guard wanted else { return }

        let status: CLAuthorizationStatus
        if #available(iOS 14.0, *) {
            status = manager.authorizationStatus
        } else {
            status = CLLocationManager.authorizationStatus()
        }
        if status == .authorizedAlways || status == .authorizedWhenInUse {
            stateLock.lock()
            hasLoggedLocationDeniedWarn = false
            stateLock.unlock()
            manager.startUpdatingLocation()
            DispatchQueue.main.async { self.isLocationKeepAliveActive = true }
            LogStore.shared.info("位置授权已生效，3km 粗略基站辅助保活已自动启动")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 仅借用 CoreLocation 后台活跃断言，不采集或存储任何位置坐标
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 忽略飞行模式或无信号时的定位回调错误
    }
}

extension KeepAlivePiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isPiPActive = true }
        startRenderLoop()
        LogStore.shared.info("画中画实时日志悬浮窗已开启")
        if autoStashPiPToRightMiddle {
            scheduleAutoStashToRightMiddle()
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        stateLock.lock()
        stashGeneration &+= 1
        let bg = !isAppInForeground
        stateLock.unlock()
        stopRenderLoop()
        DispatchQueue.main.async { self.isPiPActive = false }
        if bg && isAudioWanted {
            audioQueue.async { [weak self] in
                guard let self = self, self.isAudioWanted else { return }
                _ = self.configureAudioSession(forPiP: false)
                if self.silentPlayer?.isPlaying != true {
                    self.startSilentAudioOnAudioQueue(rebuildPlayer: false)
                }
            }
        }
        LogStore.shared.info("画中画悬浮窗已收起（已自动切换后台无感混音保活并停止渲染循环以节省显存）")
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        stopRenderLoop()
        let nsErr = error as NSError
        let boundsDesc = displayLayer.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } ?? "nil"
        LogStore.shared.warn("画中画启动失败 [\(nsErr.domain):\(nsErr.code) layer=\(boundsDesc) possible=\(pictureInPictureController.isPictureInPicturePossible)]: \(error.localizedDescription)")
    }
}

extension KeepAlivePiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        if !playing {
            onStopScriptRequested?()
        }
        pictureInPictureController.invalidatePlaybackState()
        enqueueCurrentFrame(force: true)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        if autoStartPiPOnBackground || isPiPActive {
            return false
        }
        return !(isScriptRunningProvider?() ?? false)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        enqueueCurrentFrame(force: true)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
