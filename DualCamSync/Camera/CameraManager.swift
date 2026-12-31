import AVFoundation
import CoreLocation
import CoreMedia
import CoreVideo
import Photos
import SwiftUI
import UIKit
import Observation

/// 相机管理器：整个双摄功能的唯一权威来源
/// -------------------------------------------------------------
/// 职责：
///  1. 管理 AVCaptureMultiCamSession（任意双镜头组合、逐设备格式配置）
///  2. 两路预览层 + 每路独立对焦/曝光锁定/曝光补偿
///  3. 分辨率档位 / 杜比视界 / 防抖 / 空间音频 / 录制模式 配置
///  4. 异常容错：组合探测、自动降级、运行期错误兜底、高温/内存监控
///
/// 线程模型：本类主要在主线程使用；AVFoundation 回调统一转回主队列后
/// 再修改可观察状态，避免 SwiftUI 断言崩溃。
/// 使用 Observation 框架（iOS 26 推荐）：属性变化会直接驱动 SwiftUI 刷新。
/// 注意：@Observable 宏不能作用于 NSObject 子类（Swift 硬性限制），
/// 因此本类不继承 NSObject；CLLocationManagerDelegate 由内部辅助类承担。
@Observable
final class CameraManager {
    // MARK: - HDR capability assessment

    /// A testable snapshot of the parts of an AVCaptureDevice.Format that matter
    /// to this app's dual-camera HDR pipeline. One format may produce multiple
    /// snapshots when it advertises multiple frame-rate ranges.
    struct HDRFormatCapability: Equatable {
        let width: Int32
        let height: Int32
        let minimumFPS: Double
        let maximumFPS: Double
        let supportsMultiCam: Bool
        let supportsVideoHDR: Bool
        let supportsHLGBT2020: Bool
    }

    enum HDRCapabilityReason: Equatable {
        case ready
        case noRequestedFormat(CameraSlot)
        case notMultiCamCompatible(CameraSlot)
        case noHDRFormat(CameraSlot)
        case noHLGBT2020(CameraSlot)
        case noP010Output(CameraSlot)

        var message: String {
            switch self {
            case .ready:
                return "两路均具备目标档位的多摄 HDR/HLG 格式"
            case .noRequestedFormat(let slot):
                return "\(slot.displayName) 路没有目标分辨率和帧率的格式"
            case .notMultiCamCompatible(let slot):
                return "\(slot.displayName) 路目标格式不兼容双摄会话"
            case .noHDRFormat(let slot):
                return "\(slot.displayName) 路目标格式不支持视频 HDR"
            case .noHLGBT2020(let slot):
                return "\(slot.displayName) 路目标 HDR 格式不支持 HLG/BT.2020"
            case .noP010Output(let slot):
                return "\(slot.displayName) 路合成输出不支持 P010 10-bit"
            }
        }
    }

    struct HDRCapabilityAssessment: Equatable {
        let reason: HDRCapabilityReason
        var isAvailable: Bool { reason == .ready }
        var sdrFallbackReason: String { reason.message }
    }

    /// Public-API snapshot of a MovieFileOutput video connection. It captures
    /// what the framework reports; it never changes codec configuration.
    struct MovieCodecObservation: Equatable {
        let slot: CameraSlot
        let availableCodecs: [String]
        let effectiveCodec: String?
        let hasOutputSettings: Bool
        let outputSettingKeys: [String]
        let acceptsCodecSetting: Bool
    }

    static func movieCodecDiagnostic(_ observations: [MovieCodecObservation],
                                     label: String) -> String {
        guard !observations.isEmpty else { return "模式B编码\(label)：录像输出未就绪" }
        let routes = observations.map { observation in
            let available = observation.availableCodecs.isEmpty
                ? "无"
                : observation.availableCodecs.joined(separator: ",")
            let effective = observation.effectiveCodec ?? "系统未声明"
            return "\(observation.slot.displayName){可用=\(available),当前=\(effective),"
                + "设置=\(observation.hasOutputSettings ? "有" : "无"),"
                + "键=\(observation.outputSettingKeys.joined(separator: ",")),"
                + "codecKey=\(observation.acceptsCodecSetting ? "是" : "否")}"
        }
        return "模式B编码\(label)：\(routes.joined(separator: "；"))"
    }

    /// Decides HDR eligibility without AVFoundation objects, so the exact
    /// two-camera agreement and SDR fallback reason can be unit tested.
    static func assessHDRCapability(
        preset: ResolutionPreset,
        mode: RecordingMode,
        formatsA: [HDRFormatCapability],
        formatsB: [HDRFormatCapability],
        compositeP010Support: [Bool] = []
    ) -> HDRCapabilityAssessment {
        let dimensions = preset.landscapeDimensions
        let targetFPS = Double(preset.fps)

        func reason(for slot: CameraSlot, formats: [HDRFormatCapability]) -> HDRCapabilityReason? {
            let requested = formats.filter {
                $0.width == dimensions.width && $0.height == dimensions.height
                    && $0.minimumFPS <= targetFPS && targetFPS <= $0.maximumFPS
            }
            guard !requested.isEmpty else { return .noRequestedFormat(slot) }
            let multiCam = requested.filter(\.supportsMultiCam)
            guard !multiCam.isEmpty else { return .notMultiCamCompatible(slot) }
            // isVideoHDRSupported describes the older video-HDR processing
            // mode. HLG-only 10-bit formats need not advertise that flag.
            guard multiCam.contains(where: \.supportsHLGBT2020) else { return .noHLGBT2020(slot) }
            return nil
        }

        if let reason = reason(for: .a, formats: formatsA) { return .init(reason: reason) }
        if let reason = reason(for: .b, formats: formatsB) { return .init(reason: reason) }
        if mode == .composite {
            if compositeP010Support.indices.contains(0), !compositeP010Support[0] {
                return .init(reason: .noP010Output(.a))
            }
            if compositeP010Support.indices.contains(1), !compositeP010Support[1] {
                return .init(reason: .noP010Output(.b))
            }
            if compositeP010Support.count != 2 {
                return .init(reason: .noP010Output(compositeP010Support.isEmpty ? .a : .b))
            }
        }
        return .init(reason: .ready)
    }

    // MARK: - 会话与预览层

    /// 多摄会话（支持任意双镜头组合的核心）
    let session = AVCaptureMultiCamSession()

    /// 两路独立预览层（视图层通过 PreviewLayerView 包装渲染）
    /// 在 init 中一次性创建并**永不重建**（回到 v1.0 双路预览正常的实现；
    /// 真机验证：重建全新 layer 后手动建连会被 canAddConnection 拒绝）。
    /// private(set)：本文件可赋值，视图层只读。
    private(set) var previewLayerA: AVCaptureVideoPreviewLayer!
    private(set) var previewLayerB: AVCaptureVideoPreviewLayer!
    /// 重配次数计数（诊断横幅 GEN 用；不再用于重建预览层/容器）
    var previewGeneration = 0
    private var previewConnA: AVCaptureConnection?
    private var previewConnB: AVCaptureConnection?
    @ObservationIgnored private var rotations: [CameraSlot: AVCaptureDevice.RotationCoordinator] = [:]
    @ObservationIgnored private var rotationObservers: [NSKeyValueObservation] = []

    private static func makePreviewLayer(session: AVCaptureSession) -> AVCaptureVideoPreviewLayer {
        let layer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        layer.videoGravity = .resizeAspectFill
        return layer
    }

    // MARK: - 对外状态（SwiftUI 驱动）

    var availableCameras: [CameraOption] = []
    var cameraA: CameraOption?
    var cameraB: CameraOption?
    #if DEBUG && targetEnvironment(simulator)
    private(set) var isLensPreviewForTesting = false

    /// 仅提供模拟器界面测试所需的显示值，不发现或启动摄像头，不持久化设置。
    func configureLensPreviewForTesting() {
        isLensPreviewForTesting = true
        captureAccess = CaptureAccess()
        _ = captureAccess.begin(supported: true)
        captureAccess.requestFinished()
        _ = captureAccess.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false)
        presetAvailability = Dictionary(uniqueKeysWithValues: ResolutionPreset.allCases.map { ($0, true) })
        isDolbyVisionAvailable = true
        dolbyVisionEnabled = true
        isSpatialAudioAvailable = true
        preset = .uhd30
        mode = .dualFiles
        layout = .pictureInPicture
        pipFraming = PiPFraming()
        exposureBias = [0.3, 0]
    }

    func configureDeniedPreviewForTesting() {
        isLensPreviewForTesting = true
        captureAccess = CaptureAccess()
        _ = captureAccess.begin(supported: true)
        captureAccess.requestFinished()
        _ = captureAccess.refresh(camera: .denied, microphone: .denied, active: true, busy: false)
    }

    func simulateCaptureAccess(camera: AVAuthorizationStatus, microphone: AVAuthorizationStatus) {
        guard isLensPreviewForTesting else { return }
        refreshCaptureAccess(camera: camera, microphone: microphone, active: true)
    }
    #endif
    var preset: ResolutionPreset = .uhd30
    var layout: PreviewLayout = .pictureInPicture   // 默认画中画
    var mode: RecordingMode = .dualFiles
    var dolbyVisionEnabled = false
    var spatialAudioEnabled = true
    var stabilizationEnabled = [true, true]
    var focusLockState = [false, false]      // 每路对焦锁定
    var exposureLockState = [false, false]   // 每路曝光锁定（与对焦独立）
    var exposureBias: [Float] = [0, 0]      // 每路曝光补偿

    var isRecording = false
    var isStarting = false
    /// 成片收尾中（点停止后文件仍在异步写入/保存；期间禁止再次开始录制）
    var isFinalizing = false
    var orientationLocked: Bool { isStarting || isRecording || isFinalizing }
    /// 收尾代际：每次 startRecording +1，录制器回调捕获当时的代际值。
    /// 完成回调及收尾提示都绑定本次代际；等待收尾时不允许开始下一段。
    private var finalizeToken = 0
    var recordingElapsed: TimeInterval = 0
    let recordingStorage = RecordingStorageGuard()
    var interfaceOrientation: UIInterfaceOrientation = .portrait

    /// 仅主动打开开关时可请求权限。保存时只为相册中的视频添加地点。
    var includeLocation = false
    private(set) var locationPolicy = RecordingLocationPolicy()

    /// 各档位在"当前双摄组合"下的可用性（UI 置灰用）
    var presetAvailability: [ResolutionPreset: Bool] = [:]
    var isDolbyVisionAvailable = false
    /// 杜比能力诊断摘要（真机验证用，验证后可删）：两路 formats 统计
    var hdrFormatDiagnostics = ""
    /// 运行时实测：HDR 会话下首帧输出是否 10-bit（模式A 首帧校验后为 true；
    /// 模式B MovieFileOutput 无帧回调，保持 false 表示未校验）
    var hdrPipelineVerified = false
    var hdrPipelineOK = true
    var isSpatialAudioAvailable = false
    var isMultiCamSupported = true

    var error: CameraError?
    var degradationBanner: String?
    let microphoneMeter = MicrophoneMeter()
    var pendingVideoURLs: [URL] = []
    private var alreadySavedVideoURLs: Set<URL> = []
    private var savingVideoURLs: Set<URL> = []
    private var importJobs: [() -> Void] = []
    private var importingVideo: URL?
    private var finalizationTask: UIBackgroundTaskIdentifier = .invalid
    private var recordingWarning: String?
    private(set) var recordingProgressHint: String?
    #if DEBUG && targetEnvironment(simulator)
    func configurePreviewWarningsForTesting() {
        recordingProgressHint = "A 路文件写入进度停滞，未自动停录"
        systemMonitor.updateTemperature(.serious)
    }
    #endif
    @ObservationIgnored private var writingProgress: RecordingProgress?
    var isSavingVideos: Bool { !savingVideoURLs.isEmpty }
    var hasVideosToRetry: Bool {
        !Self.videosEligibleForRetry(pendingVideoURLs, alreadySaved: alreadySavedVideoURLs).isEmpty
    }
    func isAlreadySavedVideo(_ url: URL) -> Bool { alreadySavedVideoURLs.contains(url) }

    var hasError: Bool {
        get { error != nil }
        set { if !newValue { error = nil } }
    }

    // MARK: - 私有配置

    private var audioInput: AVCaptureDeviceInput?
    private var audioMeterOutput: AVCaptureAudioDataOutput?
    private let audioMeterTap = MicrophoneMeterTap()
    private var captureAccess = CaptureAccess()
    var captureAccessReady: Bool { captureAccess.phase == .ready }
    var missingPermissionSummary: String? { captureAccess.missing }
    var isPermissionRestricted: Bool { captureAccess.restricted }
    private var mayReconfigure: Bool {
        captureAccessReady && !orientationLocked && !reframeCapture.suspended && !applyingShootingPreset
    }
    private var elapsedTimer: Timer?
    // 模式B（双文件）输出
    private var movieOutputA: AVCaptureMovieFileOutput?
    private var movieOutputB: AVCaptureMovieFileOutput?
    /// 输出刚挂接时的系统报告值。仅用于对比默认值与配置后的有效值。
    private var movieOutputDefaultCodecDiagnostics = ""
    /// Mode B HDR becomes usable only after both outputs accept and report HEVC.
    private var modeBHEVCConfiguredForHDR = false
    private var modeBHEVCRejectedForHDR = false
    private var compositeHDRRejection: String?
    private let modeBRecorder = ModeBRecorder()

    // 模式A（合成）输出
    private var videoDataOutputA: AVCaptureVideoDataOutput?
    private var videoDataOutputB: AVCaptureVideoDataOutput?
    private var audioDataOutput: AVCaptureAudioDataOutput?
    private var compositeVideoConnA: AVCaptureConnection?
    private var compositeVideoConnB: AVCaptureConnection?
    /// 本次会话合成输出是否实际为 10-bit HDR（attachCompositeOutputs 按
    /// "开关 && 格式可用"确定并记录）。录制时 ModeARecorder 以此决定杜比
    /// 写入——不能直接用 dolbyVisionEnabled：开关可能在同一次配置中被
    /// refreshDolbyCapability 自动关闭，而会话已是 10-bit；此时若按 SDR
    /// 启动（BGRA adaptor）接 P010 帧会导致 append 失败/黑帧。
    private(set) var compositeOutputIsHDR = false
    private let modeARecorder = ModeARecorder()

    /// 当前模式下的两路"录制用"视频连接（防抖/旋转统一入口）
    /// - 双文件模式：MovieFileOutput 上启用中的视频连接
    /// - 合成模式：VideoDataOutput 上启用中的视频连接
    private var activeVideoConnA: AVCaptureConnection? {
        mode == .dualFiles ? videoConnection(of: movieOutputA) : compositeVideoConnA
    }
    private var activeVideoConnB: AVCaptureConnection? {
        mode == .dualFiles ? videoConnection(of: movieOutputB) : compositeVideoConnB
    }

    /// Settings must describe the active recording route, even when a saved
    /// preference is temporarily unavailable with this pair of lenses.
    func supportsStabilization(_ slot: CameraSlot) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return true }
        #endif
        guard let a = activeVideoConnA, let b = activeVideoConnB else { return false }
        return (slot == .a ? a : b).isVideoStabilizationSupported
    }

    var spatialAudioActive: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return mode == .dualFiles && isSpatialAudioAvailable && spatialAudioEnabled }
        #endif
        return mode == .dualFiles && audioInput?.multichannelAudioMode == .firstOrderAmbisonics
    }

    /// 从任意捕获输出中取出"启用中的视频连接"
    /// 注意：AVCaptureConnection 没有 mediaType 属性，必须经 inputPorts 判断媒体类型
    private func videoConnection(of output: AVCaptureOutput?) -> AVCaptureConnection? {
        guard let output else { return nil }
        return output.connections.first {
            $0.isEnabled && $0.inputPorts.contains(where: { $0.mediaType == .video })
        }
    }

    let systemMonitor = SystemMonitor()

    // MARK: - 定位（拍摄地点）

    /// CLLocationManagerDelegate 辅助对象（CameraManager 不继承 NSObject，
    /// @Observable 宏禁止作用于 NSObject 子类；delegate 回调转发回主对象）
    private final class LocationDelegate: NSObject, CLLocationManagerDelegate {
        weak var manager: CameraManager?
        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            guard let owner = self.manager, owner.locationPolicy.authorization != manager.authorizationStatus ||
                    owner.locationPolicy.accuracy != manager.accuracyAuthorization else { return }
            owner.requestLocationIfNeeded()
        }
        func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            guard let owner = self.manager else { return }
            owner.synchronizeLocationConsent()
            if owner.captureAccessReady,
               let location = owner.locationPolicy.permitted(locations.last, generation: owner.locationPolicy.generation) {
                owner.lastLocation = location
            }
        }
        func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            // 定位失败不阻塞录制与保存：视频正常保存，只是不带拍摄地点
        }
    }

    @ObservationIgnored private lazy var locationManager = CLLocationManager()
    private var lastLocation: CLLocation?
    private let locationDelegate = LocationDelegate()

    /// Even while the authorization callback is pending, re-check the system
    /// state before accepting coordinates or handing them to Photos.
    private func synchronizeLocationConsent() {
        if locationPolicy.update(enabled: includeLocation, authorization: locationManager.authorizationStatus,
                                 accuracy: locationManager.accuracyAuthorization) {
            lastLocation = nil
            if !locationPolicy.canUseLocation { locationManager.stopUpdatingLocation() }
        }
    }

    private func requestLocationIfNeeded(explicit: Bool = false) {
        synchronizeLocationConsent()
        switch locationPolicy.request(explicit: explicit, captureReady: captureAccessReady) {
        case .askPermission:
            locationManager.requestWhenInUseAuthorization()
        case .locate:
            locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            locationManager.requestLocation()
        case .none:
            break
        }
    }

    /// 最近 10 分钟内取得的定位才视为有效（外部审查 P4：陈旧定位不应写入
    /// 新录制的视频元数据；超期/缺失返回 nil，保存时不带地点并提示）
    private func freshLocation() -> CLLocation? {
        synchronizeLocationConsent()
        return locationPolicy.permitted(lastLocation, generation: locationPolicy.generation)
    }

    // MARK: - 初始化

    init() {
        prepareForLaunch()
    }

    #if DEBUG && targetEnvironment(simulator)
    init(previewOnly: Bool) {
        if !previewOnly { prepareForLaunch() }
    }
    #endif

    private func prepareForLaunch() {
        pendingVideoURLs = RecordingRecoveryStore.pendingAtLaunch()
        alreadySavedVideoURLs = RecordingRecoveryStore.savedLocalCopies()
        pipFraming = PiPFraming.restored()
        // Make the opt-out reachable even before camera/mic authorization.
        // No location or permission request is made during this read.
        includeLocation = UserDefaults.standard.bool(forKey: SettingsKey.includeLocation)
        synchronizeLocationConsent()
        locationDelegate.manager = self
        locationManager.delegate = locationDelegate
        // 预览层在 init 中创建（session 为声明时初始化的 let，此处可安全访问）
        previewLayerA = Self.makePreviewLayer(session: session)
        previewLayerB = Self.makePreviewLayer(session: session)
        modeARecorder.manager = self
        observeAppEvents()
    }

    // MARK: - 启动流程

    /// 应用启动时调用：权限 -> 枚举镜头 -> 默认组合 -> 配置会话
    func start() {
        guard captureAccess.phase == .idle else { return }
        isMultiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported
        guard captureAccess.begin(supported: isMultiCamSupported) else {
            error = .multiCamUnsupported
            return
        }
        requestPermissions { [weak self] in
            self?.captureAccess.requestFinished()
            self?.recoverCapturePermissionsIfNeeded()
        }
    }

    func recoverCapturePermissionsIfNeeded() {
        #if DEBUG && targetEnvironment(simulator)
        guard !isLensPreviewForTesting else { return }
        #endif
        guard !orientationLocked, !reframeCapture.suspended, !applyingShootingPreset,
              captureAccess.phase == .waiting || captureAccessReady else { return }
        refreshCaptureAccess(camera: AVCaptureDevice.authorizationStatus(for: .video),
                             microphone: AVCaptureDevice.authorizationStatus(for: .audio),
                             active: UIApplication.shared.applicationState == .active)
    }

    private func refreshCaptureAccess(camera: AVAuthorizationStatus, microphone: AVAuthorizationStatus,
                                      active: Bool) {
        let busy = orientationLocked || reframeCapture.suspended || applyingShootingPreset
        let change = captureAccess.refresh(camera: camera, microphone: microphone, active: active, busy: busy)
        #if DEBUG && targetEnvironment(simulator)
        guard !isLensPreviewForTesting else { return }
        #endif
        switch change {
        case .unchanged: return
        case .revoked:
            // 只暂停空闲预览。撤销排队中的重试，不清空镜头、构图或待保存原片。
            configurationID = UUID()
            deferredConfiguration = false
            microphoneMeter.stop()
            if session.isRunning { session.stopRunning() }
            return
        case .restore:
            // 本进程内已初始化过，保留当前设置，不重新读取默认值或重复注册监控。
            applyConfiguration()
            return
        case .initialize: break
        }
        discoverCameras()
        // 恢复上次设置（镜头按 uniqueID 从可用列表找回；找不到保持 nil，
        // 由 pickDefaultCameras 兜底）。标量档位等由 applyConfiguration
        // 内的 ensurePresetSupported 在设备不支持下自动降级。
        restoreSettings()
        if cameraA == nil || cameraB == nil { pickDefaultCameras() }
        // 按设备身份恢复。缺失的镜头被替换后，旧的锁定与补偿不应套用到新镜头。
        let defaults = UserDefaults.standard
        if cameraA?.id != defaults.string(forKey: SettingsKey.cameraA) { resetLensControls(for: .a) }
        if cameraB?.id != defaults.string(forKey: SettingsKey.cameraB) { resetLensControls(for: .b) }

        applyConfiguration()
        startMicrophoneMeter()
        systemMonitor.start()
    }

    /// 枚举全部可用镜头（后置超广角/广角/长焦 + 前置）
    /// 注意：iPhone 前置摄像头的 deviceType 是 .builtInTrueDepthCamera
    /// （不是 wideAngle），漏掉它会导致"前置+后置"组合选不到，必须包含。
    private func discoverCameras() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera,
                          .builtInUltraWideCamera,
                          .builtInTelephotoCamera,
                          .builtInTrueDepthCamera],
            mediaType: .video,
            position: .unspecified
        )
        var list = discovery.devices.map(CameraOption.resolve)
        // 按 uniqueID 去重
        var seen = Set<String>()
        list = list.filter { seen.insert($0.id).inserted }
        // 前置只保留一个：iPhone 17 系列前置以多个虚拟设备暴露
        // （TrueDepth / WideAngle 等，且可能解析出不同 lensType，导致
        // 下方 position|LensType 去重键不同、列表出现两个"前置"）。
        // UI 上前置始终只有一个选项。
        var frontSeen = false
        list = list.filter { option in
            if option.position == .front {
                if frontSeen { return false }
                frontSeen = true
            }
            return true
        }
        // 后置镜头去重：同一"位置+镜头类型"只保留一个（同上注释背景）
        var seenLens = Set<String>()
        list = list.filter { seenLens.insert("\($0.position.rawValue)|\($0.lensType.rawValue)").inserted }
        // 排序：后置优先，镜头顺序 超广角->广角->长焦->前置
        let lensOrder: [LensType: Int] = [.ultraWide: 0, .wide: 1, .telephoto: 2, .front: 3]
        list.sort {
            let pa = $0.position == .front ? 1 : 0
            let pb = $1.position == .front ? 1 : 0
            if pa != pb { return pa < pb }
            return (lensOrder[$0.lensType] ?? 9) < (lensOrder[$1.lensType] ?? 9)
        }
        availableCameras = list
    }

    /// 默认组合：后置广角 + 后置超广角；无超广角则 后置广角 + 前置
    private func pickDefaultCameras() {
        let backs = availableCameras.filter { $0.position != .front }
        if let wide = backs.first(where: { $0.lensType == .wide }),
           let ultra = backs.first(where: { $0.lensType == .ultraWide }) {
            cameraA = wide
            cameraB = ultra
        } else if let wide = backs.first, let front = availableCameras.first(where: { $0.position == .front }) {
            cameraA = wide
            cameraB = front
        } else if backs.count >= 2 {
            cameraA = backs[0]
            cameraB = backs[1]
        } else if let first = availableCameras.first {
            cameraA = first
        }
    }

    // MARK: - 权限

    private func requestPermissions(completion: @escaping () -> Void) {
        // 只在首次确认时询问。相册写入仍推迟到实际保存时。
        Task { @MainActor in
            for type in [AVMediaType.video, .audio] where AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: type)
            }
            completion()
        }
    }

    // MARK: - 会话配置（任何设置变化都走这里全量重配）

    @ObservationIgnored private var configurationID = UUID()
    @ObservationIgnored private var applyingShootingPreset = false
    @ObservationIgnored private let editorSessionQueue = DispatchQueue(label: "com.dualcamsync.reframe.capture")
    @ObservationIgnored private var deferredConfiguration = false
    private(set) var reframeCapture = ReframeCaptureState()

    private func applyConfiguration() {
        guard captureAccessReady, !orientationLocked, !applyingShootingPreset else { return }
        if reframeCapture.suspended {
            deferredConfiguration = true
            return
        }
        if let failure = configureSession() { error = failure }
    }

    /// 返回本次配置的结果。应用命名预设时先验证并决定是否回滚，再更新保存值。
    private func configureSession() -> CameraError? {
        guard captureAccessReady else { return .permissionDenied }
        guard isMultiCamSupported,
              let camA = cameraA,
              let camB = cameraB else { return .captureDeviceUnavailable("双摄") }
        // 录制中不允许改动会话结构；收尾中同样不允许（录制器还在异步写文件，
        // 此刻 teardownSession 会拆掉会话导致最后一帧丢失/回调错乱）
        guard !orientationLocked else { return .configurationFailed("录制期间不能切换摄像头") }
        configurationID = UUID()
        observeRuntimeErrors(for: configurationID)

        // 降级闭环：配置前先校验当前档位可用性，不可用先自动降级再配置，
        // 避免 applyFormat 直接抛错（需求：不支持的规格自动置灰/降级）
        ensurePresetSupported(for: camA.device, and: camB.device)

        session.beginConfiguration()
        teardownSession()
        // 重置杜比诊断状态：模式/档位/镜头切换后不残留上次会话旧值
        // （模式B 无帧校验、compositeOutputIsHDR 仅模式A 有效；外部审核 P1-4）
        hdrPipelineVerified = false
        hdrPipelineOK = true
        compositeOutputIsHDR = false
        do {
            let inputA = try AVCaptureDeviceInput(device: camA.device)
            let inputB = try AVCaptureDeviceInput(device: camB.device)
            guard session.canAddInput(inputA) else {
                throw CameraError.comboUnsupported("\(camA.fullName) + \(camB.fullName)")
            }
            session.addInput(inputA)
            guard session.canAddInput(inputB) else {
                throw CameraError.comboUnsupported("\(camA.fullName) + \(camB.fullName)")
            }
            session.addInput(inputB)

            // Data-output pixel formats depend on the source activeFormat.
            // Select both device formats before attaching/configuring composite
            // outputs; MovieFileOutput must be attached before testing codecs.
            if mode == .composite {
                try applyFormat(device: camA.device, preset: preset)
                try applyFormat(device: camB.device, preset: preset)
            }
            switch mode {
            case .dualFiles:
                try attachDualFileOutputs(videoInputA: inputA, videoInputB: inputB)
            case .composite:
                try attachCompositeOutputs(videoInputA: inputA, videoInputB: inputB)
            }

            // 多摄会话中每台设备可独立配置 activeFormat。模式B的HDR不能
            // 接受系统默认落入ProRes：逐对尝试公开HEVC可用的HDR格式，任一路
            // 失败即统一恢复SDR。
            var preparedModeBHDR = false
            if mode == .dualFiles, dolbyVisionEnabled {
                preparedModeBHDR = try prepareDualFileHDRWithHEVC(deviceA: camA.device,
                                                                    deviceB: camB.device)
                if !preparedModeBHDR {
                    dolbyVisionEnabled = false
                    persistSettings()
                    showDegradationBanner("当前双摄HDR格式无法使用 HEVC，已回退普通录制")
                }
            }
            if mode == .dualFiles && !preparedModeBHDR {
                try applyFormat(device: camA.device, preset: preset)
                try applyFormat(device: camB.device, preset: preset)
            }
            if mode == .composite {
                if dolbyVisionEnabled && !configureCompositePixelFormats(useHDR: true) {
                    dolbyVisionEnabled = false
                    persistSettings()
                    showDegradationBanner("当前双摄 HDR 格式无法输出 P010，已回退普通录制")
                    try restoreCompositeSDRConfiguration()
                } else if !dolbyVisionEnabled {
                    _ = configureCompositePixelFormats(useHDR: false)
                }
            }

            // 预览层连接（手动建连）
            // 预览层在 init 中一次性创建、**永不重建**（回到 v1.0 双路预览
            // 正常的实现）。多次真机验证：重建全新 previewLayer 实例后，
            // 手动 AVCaptureConnection 会被 canAddConnection 拒绝
            // （"会话拒绝连接，N 个视频端口均被拒"）；而首次创建的层
            // 在 addInput 后可正常建连。重配只走 teardown（移除旧连接）+
            // 同层重新建连，previewGeneration 仅作为重配次数计数供诊断。
            previewGeneration += 1
            previewConnA = makePreviewConnection(layer: previewLayerA, input: inputA)
            previewConnB = makePreviewConnection(layer: previewLayerB, input: inputB)

            // 音频输入（立体声 / 空间音频）
            try attachAudioInput()

            // 防抖 / 方向 / 杜比（输出编码器必须在 commit 前设置）
            applyStabilization()
            applyOrientation()
            try refreshDolbyCapability()
            attachMicrophoneMeterTapIfPossible()
            // 附加电平输出已先自行回退。系统压力仅提示，不能据此停录或切换档位。
            if applyingShootingPreset, session.hardwareCost > 1 {
                throw CameraError.configurationFailed("预设超出当前设备的双摄硬件能力")
            }

            session.commitConfiguration()
            if applyingShootingPreset, session.hardwareCost > 1 {
                return .configurationFailed("预设超出当前设备的双摄硬件能力")
            }
            bindRotation(inputA.device, slot: .a, layer: previewLayerA)
            bindRotation(inputB.device, slot: .b, layer: previewLayerB)
            session.startRunning()
            startMicrophoneMeter()
            refreshCapabilities()
            // 恢复的对焦锁/曝光锁/曝光补偿在此应用到设备（startRunning 后
            // 设置设备属性不需要重配会话；保证 UI 状态与设备一致——否则
            // 二次启动后 UI 显示"已锁定/EV+1.0"而设备实际没锁/没补偿）
            restoreDeviceCaptureStates()
            // 杜比的 10-bit HDR 格式已在 applyFormat（commit 前）切好；
            // 不再在 startRunning 后切换 activeFormat（多摄下会卡顿闪退）

            // 预览连接建立失败不能静默：双摄预览只有一路，用户无法发现。
            // 自愈：双摄首次配置存在系统时序问题，延迟重配一次通常可恢复双路；
            // 有次数上限。**首次失败不立即弹错**：若重试成功则不打扰用户，
            // 重试仍失败才上报（避免 alert 残留 + 实际已恢复的矛盾状态）。
            let aOK = previewConnA != nil
            let bOK = previewConnB != nil
            if !aOK || !bOK {
                if previewRetryCount < 1, !applyingShootingPreset {
                    previewRetryCount += 1
                    let attempt = configurationID
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        guard self?.configurationID == attempt else { return }
                        self?.applyConfiguration()
                    }
                } else {
                    return .configurationFailed(
                        "预览层建立失败（A 路\(Self.describeFailure(previewConnA, lastFailure: lastPreviewFailureA))、"
                        + "B 路\(Self.describeFailure(previewConnB, lastFailure: lastPreviewFailureB))）")
                }
            } else {
                previewRetryCount = 0
                // 建连成功后**再显式应用一次方向**：若本次重配存在"建连失败
                // → 0.4s 延迟重配"窗口，A 路连接角度可能未被设置（停在系统
                // 默认方向，与 B 差 180°——用户实测横屏时镜头 A 倒 180°）。
                // startRunning 后补设 videoRotationAngle 依然有效且安全。
                applyOrientation()
            }
            return nil
        } catch {
            session.commitConfiguration()
            session.stopRunning()
            return (error as? CameraError) ?? .configurationFailed(error.localizedDescription)
        }
    }

    /// 清空会话：移除全部输入/输出/手动连接（重配前置动作）
    private func teardownSession() {
        rotationObservers.forEach { $0.invalidate() }
        rotationObservers.removeAll()
        rotations.removeAll()
        microphoneMeter.stop()
        audioMeterOutput?.setSampleBufferDelegate(nil, queue: nil)
        audioMeterOutput = nil
        if let c = previewConnA { session.removeConnection(c) }
        if let c = previewConnB { session.removeConnection(c) }
        previewConnA = nil
        previewConnB = nil
        compositeVideoConnA = nil
        compositeVideoConnB = nil
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        modeBRecorder.detach()
        modeARecorder.detach()
        movieOutputA = nil
        movieOutputB = nil
        movieOutputDefaultCodecDiagnostics = ""
        modeBHEVCConfiguredForHDR = false
        modeBHEVCRejectedForHDR = false
        compositeHDRRejection = nil
        videoDataOutputA = nil
        videoDataOutputB = nil
        audioDataOutput = nil
        audioInput = nil
    }

    /// 手动创建预览层连接（多摄会话禁止自动建连）
    /// 失败时记录具体原因（lastPreviewFailure*），错误提示区分
    /// "端口缺失"与"会话拒绝建连"两种情形，便于真机定位。
    /// 端口策略：**遍历该输入的全部视频端口逐个尝试**——
    /// 部分镜头（如超广角）的输入可能含辅助/虚拟视频端口，
    /// 用 first(where:) 选中它们时 canAddConnection 会拒绝 → 一路黑屏。
    private func makePreviewConnection(layer: AVCaptureVideoPreviewLayer,
                                       input: AVCaptureDeviceInput) -> AVCaptureConnection? {
        // 防御：若 layer 已存在连接（某些系统版本在 addInput 时可能
        // 自动为关联的预览层建连），直接复用，避免手动建连失败。
        if let existing = layer.connection {
            return existing
        }
        let videoPorts = input.ports.filter { $0.mediaType == .video }
        guard let firstPort = videoPorts.first else {
            if layer === previewLayerA { lastPreviewFailureA = "端口缺失" } else { lastPreviewFailureB = "端口缺失" }
            return nil
        }
        // 首选第一个视频端口（v1.0 双路预览正常即此实现）；
        // 失败时再遍历其余视频端口兜底（部分镜头含虚拟/辅助端口会拒连）
        let candidates = [firstPort] + videoPorts.dropFirst()
        for port in candidates {
            let conn = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
            guard session.canAddConnection(conn) else { continue }
            // 前置不镜像（需求：前置摄像头不允许镜像）
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
            session.addConnection(conn)
            if layer === previewLayerA { lastPreviewFailureA = nil } else { lastPreviewFailureB = nil }
            return conn
        }
        if layer === previewLayerA {
            lastPreviewFailureA = "会话拒绝建连（\(videoPorts.count) 个视频端口均被拒）"
        } else {
            lastPreviewFailureB = "会话拒绝建连（\(videoPorts.count) 个视频端口均被拒）"
        }
        return nil
    }

    private var lastPreviewFailureA: String?
    private var lastPreviewFailureB: String?
    /// 预览自愈重试计数（双摄首次配置时序问题，允许自动重配一次）
    private var previewRetryCount = 0

    // MARK: - 诊断（临时：真机定位 B 路预览 / 面板展开 / 录制 UI 刷新问题）
    /// 两路预览连接建立状态（含失败原因），供诊断横幅展示
    var previewConnStatus: (a: String, b: String) {
        (Self.describeFailure(previewConnA, lastFailure: lastPreviewFailureA),
         Self.describeFailure(previewConnB, lastFailure: lastPreviewFailureB))
    }
    /// 两路预览连接当前旋转角 / 镜像状态（诊断横幅 ANG 行用：
    /// 定位"横屏镜头 A 倒 180°"——若 A 角度为 -1 或与 B 不一致即方向未应用）
    var previewAngleA: CGFloat { previewConnA?.videoRotationAngle ?? -1 }
    var previewAngleB: CGFloat { previewConnB?.videoRotationAngle ?? -1 }
    var previewMirrorA: Bool { previewConnA?.isVideoMirrored ?? false }
    var previewMirrorB: Bool { previewConnB?.isVideoMirrored ?? false }
    /// 会话是否正在运行（诊断用）
    var isSessionRunning: Bool { session.isRunning }

    private static func describeFailure(_ conn: AVCaptureConnection?, lastFailure: String?) -> String {
        conn != nil ? "正常" : (lastFailure ?? "未知原因")
    }

    /// 逐设备配置分辨率/帧率
    private func applyFormat(device: AVCaptureDevice,
                             preset: ResolutionPreset,
                             hdrFormatOverride: AVCaptureDevice.Format? = nil) throws {
        let dims = preset.landscapeDimensions
        let targetFPS = Double(preset.fps)
        // 杜比开启时优先选同尺寸/同帧率的 10-bit HDR 格式（DV 内容必须由
        // 10-bit 承载）。**必须在 commit 前完成格式切换**：真机验证在多摄
        // 会话 startRunning 后切换 activeFormat 会卡顿闪退（原实现把
        // applyHDRFormatIfNeeded 放在 commit+startRunning 之后调用，
        // 即"杜比一开就闪退"的直接原因）。
        var format: AVCaptureDevice.Format?
        // Device-format eligibility is checked first. Output codec/pixel format
        // support is checked only after the devices and outputs are configured.
        var isHDRFormat = false
        if let hdrFormatOverride {
            format = hdrFormatOverride
            isHDRFormat = true
        } else if dolbyVisionEnabled && hdrCaptureFormatsAvailable() {
            format = findHDRFormat(for: device, width: dims.width, height: dims.height)
            isHDRFormat = format != nil
        }
        if format == nil {
            // SDR 回退同样只选多摄兼容格式：与 HDR 判据 isMultiCamSupported
            // 同口径（外部审查 P2——单摄格式在双摄会话配置/运行时会出错）
            let sdrCandidates = device.formats.filter { f in
                let fd = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return f.isMultiCamSupported
                    && fd.width == dims.width && fd.height == dims.height
                    && f.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= targetFPS && targetFPS <= $0.maxFrameRate
                    }
            }
            let codecCandidates = sdrCandidates.filter {
                Self.isMovieHDRSubtypeEligible(CMFormatDescriptionGetMediaSubType($0.formatDescription))
            }
            format = codecCandidates.first {
                let subtype = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            } ?? codecCandidates.first
        }
        guard let format else {
            throw CameraError.presetUnsupported(preset)
        }
        // 设备配置类调用必须 lock；lock 失败绝不能继续（未锁定设备 unlock 会抛 NSException）
        guard (try? device.lockForConfiguration()) != nil else {
            throw CameraError.configurationFailed("设备配置锁获取失败（\(device.localizedName)）")
        }
        device.activeFormat = format
        print("DCS capture format device=\(device.localizedName) subtype=\(Self.fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription))) HDR=\(isHDRFormat) preset=\(preset.rawValue)")
        let duration = CMTime(value: 1, timescale: CMTimeScale(preset.fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        // 杜比：显式使能硬件 HDR 采集并切 HLG/BT.2020 色域。色域是设备级
        // 属性（AVCaptureDevice.activeColorSpace，AVCaptureConnection 无
        // setActiveColorSpace），必须与 activeFormat 一起在 lock 内设置、
        // commit 前完成。isHDRFormat 与 findHDRFormat 完全同源：HDR 格式
        // 在多摄兼容子集内由系统保证可持续运行，且 activeColorSpace =
        // .HLG_BT2020 时 HDR 强制开启（Apple 文档），与系统相机同源行为。
        if dolbyVisionEnabled, isHDRFormat {
            device.activeColorSpace = .HLG_BT2020
            // 不再手动设置 isVideoHDREnabled：真机实测该 setter 抛异常
            // （SIGABRT，崩溃栈 -[AVCaptureFigVideoDevice setVideoHDREnabled:]
            // _block_invoke）。iOS 26 上 HDR 使能由 activeColorSpace 托管：
            // .HLG_BT2020 时系统强制开启 HDR（Apple 文档），无需也不能
            // 手动置 true。
        } else {
            // 显式复位 SDR（不依赖系统切换 activeFormat 时的隐式回退——
            // 行为未保证）：开过杜比再关（含自动关闭）后，8-bit 格式上
            // 不允许残留 HLG 色域，否则 SDR 录制会按 HLG 解释 8-bit 像素
            // 导致偏色发暗（外部审核 P1-2，唯一 SDR 回归点）。
            // .sRGB 为所有格式支持的基础色域，lock 内设置安全；HDR 使能
            // 随色域自动关闭（.sRGB 非 HDR 色域），同样不手动设置。
            device.activeColorSpace = .sRGB
        }
        device.unlockForConfiguration()
    }

    /// AVCaptureDevice.Format media subtypes that represent high-bandwidth
    /// ProRes/RAW capture paths. These are deliberately excluded from Mode B
    /// HDR candidates because MovieFileOutput exposes no HEVC choice on them.
    private static let incompatibleMovieHDRSubtypes: Set<FourCharCode> = [
        0x78343232, // x422: 10-bit 4:2:2 capture (ProRes-oriented)
        0x61706368, // apch
        0x6170636E, // apcn
        0x6170636F, // apco
        0x61706373, // apcs
        0x61707271, // aprq
        0x61727061, // apra
    ]

    private static let preferredHEVCHDRSubtypes: Set<FourCharCode> = [
        0x78343230, // x420: 10-bit 4:2:0 video range
        0x78663230, // xf20: 10-bit 4:2:0 full range
    ]

    static func isMovieHDRSubtypeEligible(_ subtype: FourCharCode) -> Bool {
        !incompatibleMovieHDRSubtypes.contains(subtype)
    }

    static func movieHDRSubtypePriority(_ subtype: FourCharCode) -> Int {
        preferredHEVCHDRSubtypes.contains(subtype) ? 0 : 1
    }

    private static func fourCC(_ value: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
        ]
        return String(bytes: bytes, encoding: .macOSRoman) ?? String(format: "0x%08X", value)
    }

    private func hdrFormats(for device: AVCaptureDevice,
                            width: Int32,
                            height: Int32,
                            fps: Int? = nil) -> [AVCaptureDevice.Format] {
        let targetFPS = Double(fps ?? preset.fps)
        return device.formats.filter { format in
            guard format.isMultiCamSupported,
                  format.supportedColorSpaces.contains(.HLG_BT2020) else { return false }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dimensions.width == width && dimensions.height == height
                && format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= targetFPS && targetFPS <= $0.maxFrameRate
                }
        }
    }

    /// Mode A can use every HDR-capable capture format. Mode B is narrower:
    /// it deliberately excludes formats whose MovieFileOutput path is ProRes/
    /// RAW-only, then prefers 10-bit 4:2:0 candidates.
    private func hevcMovieHDRFormats(for device: AVCaptureDevice,
                                     width: Int32,
                                     height: Int32) -> [AVCaptureDevice.Format] {
        hdrFormats(for: device, width: width, height: height)
            .filter { Self.isMovieHDRSubtypeEligible(CMFormatDescriptionGetMediaSubType($0.formatDescription)) }
            .sorted {
            let lhs = CMFormatDescriptionGetMediaSubType($0.formatDescription)
            let rhs = CMFormatDescriptionGetMediaSubType($1.formatDescription)
            let lhsPriority = Self.movieHDRSubtypePriority(lhs)
            let rhsPriority = Self.movieHDRSubtypePriority(rhs)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs < rhs
            }
    }

    /// Applies an HDR format pair, then uses public MovieFileOutput APIs to
    /// prove both routes can actually select HEVC before HDR is retained.
    private func prepareDualFileHDRWithHEVC(deviceA: AVCaptureDevice,
                                            deviceB: AVCaptureDevice) throws -> Bool {
        modeBHEVCRejectedForHDR = false
        let dimensions = preset.landscapeDimensions
        let formatsA = hevcMovieHDRFormats(for: deviceA, width: dimensions.width, height: dimensions.height)
        let formatsB = hevcMovieHDRFormats(for: deviceB, width: dimensions.width, height: dimensions.height)
        guard !formatsA.isEmpty, !formatsB.isEmpty else {
            modeBHEVCRejectedForHDR = true
            return false
        }

        for formatA in formatsA {
            for formatB in formatsB {
                let subtypeA = Self.fourCC(CMFormatDescriptionGetMediaSubType(formatA.formatDescription))
                let subtypeB = Self.fourCC(CMFormatDescriptionGetMediaSubType(formatB.formatDescription))
                print("DCS ModeB HDR candidate A=\(subtypeA) B=\(subtypeB)")
                try applyFormat(device: deviceA, preset: preset, hdrFormatOverride: formatA)
                try applyFormat(device: deviceB, preset: preset, hdrFormatOverride: formatB)
                modeBHEVCConfiguredForHDR = false
                if configureDualFileHEVCForCurrentFormats() {
                    modeBHEVCConfiguredForHDR = true
                    print("DCS ModeB HDR selected A=\(subtypeA) B=\(subtypeB) codec=hvc1")
                    return true
                }
            }
        }
        modeBHEVCRejectedForHDR = true
        return false
    }

    /// Requests only the public HEVC codec setting through the existing narrow
    /// ObjC exception boundary. A partial result is rejected as a whole.
    private func configureDualFileHEVCForCurrentFormats() -> Bool {
        guard let outA = movieOutputA, let outB = movieOutputB else { return false }
        for out in [outA, outB] {
            guard out.availableVideoCodecTypes.contains(.hevc) else {
                print("DCS ModeB HDR rejected: HEVC absent available=\(out.availableVideoCodecTypes.map(\.rawValue))")
                return false
            }
            let videoConnections = out.connections.filter {
                $0.isEnabled && $0.inputPorts.contains(where: { $0.mediaType == .video })
            }
            guard !videoConnections.isEmpty else { return false }
            for connection in videoConnections {
                guard out.supportedOutputSettingsKeys(for: connection).contains(AVVideoCodecKey) else {
                    print("DCS ModeB HDR rejected: connection lacks AVVideoCodecKey")
                    return false
                }
                if let reason = CaptureOutputSettingsGuard.failure(
                    forSettings: [AVVideoCodecKey: AVVideoCodecType.hevc], output: out, connection: connection
                ) {
                    print("DCS ModeB HDR rejected: HEVC setting \(reason)")
                    return false
                }
                let effective = out.outputSettings(for: connection)[AVVideoCodecKey]
                let codec = (effective as? AVVideoCodecType)?.rawValue ?? (effective as? String)
                guard codec == AVVideoCodecType.hevc.rawValue else {
                    print("DCS ModeB HDR rejected: effective codec=\(codec ?? "none")")
                    return false
                }
            }
        }
        return true
    }

    /// 麦克风输入 + 空间音频/立体声模式
    private func attachAudioInput() throws {
        guard let mic = AVCaptureDevice.default(for: .audio) else {
            throw CameraError.captureDeviceUnavailable("麦克风")
        }
        let input = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(input) else {
            throw CameraError.captureDeviceUnavailable("麦克风")
        }
        session.addInput(input)
        audioInput = input

        // 空间音频能力（一阶Ambisonics）探测
        isSpatialAudioAvailable = input.isMultichannelAudioModeSupported(.firstOrderAmbisonics)

        // 空间音频仅"双文件模式（MovieFileOutput）"原生支持；
        // 合成模式（AVAssetWriter）v1 只保证立体声，空间音频在 UI 置灰。
        let wantSpatial = spatialAudioEnabled && isSpatialAudioAvailable && mode == .dualFiles
        let targetMode: AVCaptureMultichannelAudioMode = wantSpatial ? .firstOrderAmbisonics : .stereo
        if input.isMultichannelAudioModeSupported(targetMode) {
            input.multichannelAudioMode = targetMode
        }
    }

    /// A single lightweight tap reuses the existing microphone input. It is
    /// optional: capture/encoding takes priority if adding it exceeds the
    /// current MultiCam budget. Never add another input or reconfigure routing.
    private func attachMicrophoneMeterTapIfPossible() {
        guard mode == .dualFiles, let input = audioInput else { return }
        let ports = input.ports.filter { $0.mediaType == .audio }
        guard !ports.isEmpty else { return }
        let movies = [movieOutputA, movieOutputB].compactMap { $0 }
        func codecSnapshot() -> [[String]] {
            movies.map { output in
                var snapshot = output.availableVideoCodecTypes.map(\.rawValue).sorted()
                if let video = videoConnection(of: output) {
                    let value = output.outputSettings(for: video)[AVVideoCodecKey]
                    snapshot.append((value as? AVVideoCodecType)?.rawValue ?? (value as? String) ?? "")
                }
                return snapshot
            }
        }
        let originalCodecs = codecSnapshot()
        let originalAudioMode = input.multichannelAudioMode
        let output = AVCaptureAudioDataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: ports, output: output)
        guard session.canAddConnection(connection) else {
            session.removeOutput(output)
            return
        }
        session.addConnection(connection)
        guard session.hardwareCost <= 1, session.systemPressureCost <= 1,
              input.multichannelAudioMode == originalAudioMode,
              codecSnapshot() == originalCodecs else {
            session.removeConnection(connection)
            session.removeOutput(output)
            return
        }
        output.setSampleBufferDelegate(audioMeterTap, queue: audioMeterTap.queue)
        audioMeterOutput = output
    }

    private func startMicrophoneMeter() {
        microphoneMeter.start { [weak self] in
            guard let self else {
                return .init(inputName: nil, sessionRunning: false, interrupted: false,
                             foreground: false, connections: [])
            }
            let route = AVAudioSession.sharedInstance().currentRoute.inputs
                .map(\.portName).joined(separator: "、")
            let name = self.audioInput.map { route.isEmpty ? $0.device.localizedName : route }
            let connections = [self.audioMeterOutput?.connection(with: .audio),
                               self.audioDataOutput?.connection(with: .audio),
                               self.movieOutputA?.connection(with: .audio),
                               self.movieOutputB?.connection(with: .audio)].compactMap { $0 }
            return .init(inputName: name, sessionRunning: self.session.isRunning,
                         interrupted: self.session.isInterrupted,
                         foreground: UIApplication.shared.applicationState == .active,
                         connections: connections)
        }
    }

    /// nil leaves the connection entirely under recorder ownership, including
    /// the startup and stop-boundary windows. The UI can still sample meters.
    func previewMeterConnectionTarget(state: UIApplication.State, running: Bool,
                                       interrupted: Bool) -> Bool? {
        guard mayReconfigure, running, !interrupted else { return nil }
        if state == .active { return true }
        // Only the dedicated dual-file tap can be switched off in background.
        // The composite connection also supplies audio samples to the writer.
        if state == .background && mode == .dualFiles { return false }
        return nil
    }

    private func syncPreviewAudioMeterIfSafe() {
        guard let enabled = previewMeterConnectionTarget(state: UIApplication.shared.applicationState,
                                                         running: session.isRunning,
                                                         interrupted: session.isInterrupted) else { return }
        let output = mode == .dualFiles ? audioMeterOutput : audioDataOutput
        guard let connection = output?.connection(with: .audio), connection.isEnabled != enabled else { return }
        connection.isEnabled = enabled
    }

    // MARK: - 模式B：双独立文件（MovieFileOutput）

    private func attachDualFileOutputs(videoInputA: AVCaptureDeviceInput,
                                       videoInputB: AVCaptureDeviceInput) throws {
        let outA = AVCaptureMovieFileOutput()
        let outB = AVCaptureMovieFileOutput()
        for output in [outA, outB] {
            guard session.canAddOutput(output) else { throw CameraError.configurationFailed("无法添加录像输出") }
            session.addOutput(output)
        }
        movieOutputA = outA
        movieOutputB = outB

        // 每个 MovieFileOutput 会自动为所有视频/音频端口建连，
        // 必须关闭"不属于自己"的那路视频连接，保证每个文件只含一路画面。
        constrainMovieOutput(outA, keep: videoInputA)
        constrainMovieOutput(outB, keep: videoInputB)

        // 杜比色域/10-bit 由 applyFormat 在设备级完成（activeColorSpace +
        // activeFormat 同锁设置）；HEVC 编码器在选定设备格式后配置
        // 按可用性设置（applyOutputCodec），此处无需连接级配置。
        modeBRecorder.attach(outputA: outA, outputB: outB)
        // Capture the framework's initial choice before any SDR codec request.
        // HDR preparation will explicitly select HEVC after device formats change.
        movieOutputDefaultCodecDiagnostics = movieOutputCodecDiagnostics(label: "默认")
        // 录制完成/失败回调由 startRecording 按"收尾代际"统一设置
        // （attach 阶段不设：回调只在本轮录制触发，且需捕获当时的 token）
    }

    /// 关闭 MovieFileOutput 上不属于指定镜头的视频连接（音频连接保持启用）
    private func constrainMovieOutput(_ output: AVCaptureMovieFileOutput, keep: AVCaptureDeviceInput) {
        for conn in output.connections {
            guard conn.inputPorts.contains(where: { $0.mediaType == .video }) else {
                if conn.inputPorts.contains(where: { $0.mediaType == .audio }) { conn.isEnabled = true }
                continue
            }
            conn.isEnabled = Self.carriesVideo(conn, from: keep)
            // 录制输出同样不镜像（前置不允许镜像）
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
        }
    }

    // 同一输入可能暴露虚拟或辅助端口，连接必须来自本次配置的实际输入。
    private static func carriesVideo(_ connection: AVCaptureConnection,
                                     from input: AVCaptureDeviceInput) -> Bool {
        connection.inputPorts.contains { port in
            port.mediaType == .video && input.ports.contains { $0 === port }
        }
    }

    // MARK: - 模式A：合成单条（视频数据输出 + AVAssetWriter）

    private func attachCompositeOutputs(videoInputA: AVCaptureDeviceInput,
                                        videoInputB: AVCaptureDeviceInput) throws {
        let outA = AVCaptureVideoDataOutput()
        let outB = AVCaptureVideoDataOutput()
        let outAudio = AVCaptureAudioDataOutput()

        // Store outputs before connecting them. Pixel format selection happens
        // afterwards, once both source formats and connections are configured.
        videoDataOutputA = outA
        videoDataOutputB = outB
        audioDataOutput = outAudio

        for out in [outA, outB] {
            out.alwaysDiscardsLateVideoFrames = true
        }
        outA.setSampleBufferDelegate(modeARecorder, queue: modeARecorder.videoQueueA)
        outB.setSampleBufferDelegate(modeARecorder, queue: modeARecorder.videoQueueB)
        outAudio.setSampleBufferDelegate(modeARecorder, queue: modeARecorder.audioQueue)

        for output in [outA, outB, outAudio] as [AVCaptureOutput] {
            guard session.canAddOutput(output) else { throw CameraError.configurationFailed("无法添加合成输出") }
            session.addOutput(output)
        }

        // 每个数据输出同样会自动为两路视频建连：关闭不属于自己的那路
        compositeVideoConnA = constrainDataOutput(outA, keep: videoInputA)
        compositeVideoConnB = constrainDataOutput(outB, keep: videoInputB)

        modeARecorder.attach(videoOutputA: outA, videoOutputB: outB,
                             audioOutput: outAudio,
                             connA: compositeVideoConnA, connB: compositeVideoConnB)
        // 运行时校验（模式A 才有帧回调）：HDR 会话下首帧实测输出像素格式，
        // 验证"请求 P010 是否真生效"。模式B MovieFileOutput 无帧回调，
        // 由系统编码器内部保证，不做此校验。
        modeARecorder.onHDRPipelineVerified = { [weak self, weak outA] isP010 in
            guard let self, let outA, self.videoDataOutputA === outA else { return }
            let expectedHDR = self.compositeOutputIsHDR
            // HDR 会话必须输出 10-bit；SDR 会话意外输出 10-bit 也是链路错配信号
            let ok = expectedHDR ? isP010 : !isP010
            self.hdrPipelineVerified = true
            self.hdrPipelineOK = ok
            // The recorder validates both live inputs itself. A delayed preview
            // probe must not abort a recording that has already started.
            if expectedHDR && !isP010 && !self.isRecording && !self.isFinalizing {
                self.error = .recordingFailed("HDR 采集未输出 10-bit，请关闭 HDR 后重试")
            }
        }
        // 录制完成/失败回调由 startRecording 按"收尾代际"统一设置
    }

    static func preferredP010Format(in formats: [OSType]) -> OSType? {
        [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
         kCVPixelFormatType_420YpCbCr10BiPlanarFullRange].first { formats.contains($0) }
    }

    /// Query only connected outputs, after the HDR device formats are active.
    /// Validate both routes before changing either output's settings.
    @discardableResult
    private func configureCompositePixelFormats(useHDR: Bool) -> Bool {
        guard let outA = videoDataOutputA, let outB = videoDataOutputB else { return false }
        var formats: [OSType] = []
        for (slot, output) in [("A", outA), ("B", outB)] {
            let available = output.availableVideoPixelFormatTypes
            print("DCS ModeA pixels route=\(slot) available=\(available.map(Self.fourCC)) HDR=\(useHDR)")
            if useHDR {
                guard let p010 = Self.preferredP010Format(in: available) else {
                    compositeHDRRejection = "\(slot) 路在 HDR 格式下未提供 P010 10-bit"
                    return false
                }
                formats.append(p010)
            } else {
                formats.append(kCVPixelFormatType_32BGRA)
            }
        }
        for (output, format) in zip([outA, outB], formats) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        }
        compositeOutputIsHDR = useHDR
        return true
    }

    /// Keep the composite output and device formats in one color pipeline when
    /// post-format P010 validation declines HDR. This runs inside the existing
    /// session configuration transaction.
    private func restoreCompositeSDRConfiguration() throws {
        compositeOutputIsHDR = false
        if let camA = cameraA, let camB = cameraB {
            try applyFormat(device: camA.device, preset: preset)
            try applyFormat(device: camB.device, preset: preset)
        }
        _ = configureCompositePixelFormats(useHDR: false)
    }

    private func constrainDataOutput(_ output: AVCaptureVideoDataOutput,
                                     keep: AVCaptureDeviceInput) -> AVCaptureConnection? {
        var kept: AVCaptureConnection?
        for conn in output.connections {
            guard conn.inputPorts.contains(where: { $0.mediaType == .video }) else { continue }
            let belongs = Self.carriesVideo(conn, from: keep)
            conn.isEnabled = belongs
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
            if belongs { kept = conn }
        }
        return kept
    }

    // MARK: - 防抖 / 方向 / 杜比

    /// 两路可分别开启/关闭防抖（系统自动选择最佳档位）
    private func applyStabilization() {
        guard let connA = activeVideoConnA, let connB = activeVideoConnB else { return }
        applyStabilization(conn: connA, enabled: stabilizationEnabled[0])
        applyStabilization(conn: connB, enabled: stabilizationEnabled[1])
    }

    private func applyStabilization(conn: AVCaptureConnection, enabled: Bool) {
        guard conn.isVideoStabilizationSupported else { return }
        conn.preferredVideoStabilizationMode = enabled ? .auto : .off
    }

    /// 预览跟随设备方向（录制中锁定，不中途旋转）
    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        guard !orientationLocked, orientation != .unknown else { return }
        interfaceOrientation = orientation
        applyOrientation()
    }

    private func bindRotation(_ device: AVCaptureDevice, slot: CameraSlot,
                              layer: AVCaptureVideoPreviewLayer) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotations[slot] = coordinator
        // 预览层装入窗口和旋转时，系统按这台相机实际安装方向在主队列通知。
        rotationObservers.append(coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                      options: [.new]) { [weak self] sender, _ in
            guard let self, self.rotations[slot] === sender else { return }
            self.applyOrientation()
        })
    }

    private func applyOrientation() {
        guard !orientationLocked, !reframeCapture.suspended else { return }
        for slot in CameraSlot.allCases {
            let preview = slot == .a ? previewConnA : previewConnB
            let layer = slot == .a ? previewLayerA : previewLayerB
            let movie = slot == .a ? movieOutputA : movieOutputB
            var connections = [preview, slot == .a ? compositeVideoConnA : compositeVideoConnB]
                .compactMap { $0 }
            if let movie {
                connections += movie.connections.filter { connection in
                    connection.isEnabled && connection.inputPorts.contains { $0.mediaType == .video }
                }
            }
            let coordinator = rotations[slot]
            let mounted = (layer?.superlayer?.delegate as? UIView)?.window != nil
            let angle = Self.resolvedRotation(
                preview: mounted ? coordinator?.videoRotationAngleForHorizonLevelPreview : nil,
                capture: coordinator?.videoRotationAngleForHorizonLevelCapture,
                physical: UIDevice.current.orientation, interface: interfaceOrientation,
                isFront: device(for: slot)?.position == .front)
            for connection in connections where connection.videoRotationAngle != angle {
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            }
        }
    }

    /// 预览与成片保持同一构图。旋转锁、倒置或平放时，物理方向不一定等于界面方向。
    /// 只有预览层尚未挂载且界面与设备一致时才用按重力计算的采集角度。
    static func resolvedRotation(preview: CGFloat?, capture: CGFloat?, physical: UIDeviceOrientation,
                                 interface: UIInterfaceOrientation, isFront: Bool) -> CGFloat {
        if let preview, preview.isFinite { return preview }
        switch (physical, interface) {
        case (.portrait, .portrait), (.portraitUpsideDown, .portraitUpsideDown),
             (.landscapeRight, .landscapeLeft), (.landscapeLeft, .landscapeRight):
            if let capture, capture.isFinite { return capture }
        default: break
        }
        return rotationAngle(for: interface, isFront: isFront)
    }

    /// 仅在系统方向还未就绪时沿用原有设备的初始值。
    static func rotationAngle(for orientation: UIInterfaceOrientation, isFront: Bool = false) -> CGFloat {
        let back: CGFloat
        switch orientation {
        case .portrait:              back = 90
        case .portraitUpsideDown:    back = 270
        case .landscapeLeft:         back = 180
        case .landscapeRight:        back = 0
        default:                     back = 90
        }
        guard isFront else { return back }
        // 前置：传感器竖装，独立映射（不能从后置派生）
        switch orientation {
        case .portrait:              return 0
        case .portraitUpsideDown:    return 180
        case .landscapeLeft:         return 270
        case .landscapeRight:        return 90
        default:                     return 0
        }
    }

    // Dolby Vision 8.4 uses HEVC; a sample-entry FourCC is not a capture codec API.

    /// 杜比视界能力探测 + 输出编码器设置（**必须在 commitConfiguration 之前调用**）
    /// -----------------------------------------------------------------------
    /// 判据（全部满足才可用）：
    ///  1. 当前档位（preset 尺寸+帧率）两路都有 10-bit HDR 采集格式；
    /// 当前档位两路是否都有 HDR 采集格式（杜比判定核心条件；与
    /// applyFormat 实际切到的格式完全同源。HDR 格式判定使用官方能力标志
    /// isMultiCamSupported + HLG/BT.2020 色域；旧 video-HDR 标志仅诊断）
    private func hdrCaptureFormatsAvailable() -> Bool {
        guard let camA = cameraA, let camB = cameraB else { return false }
        let dimensions = preset.landscapeDimensions
        return [camA.device, camB.device].allSatisfy {
            findHDRFormat(for: $0, width: dimensions.width, height: dimensions.height) != nil
        }
    }

    private func hdrFormatCapabilities(for device: AVCaptureDevice) -> [HDRFormatCapability] {
        device.formats.flatMap { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format.videoSupportedFrameRateRanges.map {
                HDRFormatCapability(
                    width: dimensions.width,
                    height: dimensions.height,
                    minimumFPS: $0.minFrameRate,
                    maximumFPS: $0.maxFrameRate,
                    supportsMultiCam: format.isMultiCamSupported,
                    supportsVideoHDR: format.isVideoHDRSupported,
                    supportsHLGBT2020: format.supportedColorSpaces.contains(.HLG_BT2020)
                )
            }
        }
    }

    /// One shared assessment powers the UI availability, format selection gate,
    /// and diagnostic fallback reason. It deliberately requires both routes to
    /// agree; a partial HDR session is never presented as an HDR option.
    private func currentHDRCapabilityAssessment() -> HDRCapabilityAssessment {
        guard let camA = cameraA, let camB = cameraB else {
            return .init(reason: .noRequestedFormat(.a))
        }
        let p010Support: [Bool]
        switch mode {
        case .dualFiles:
            p010Support = []
        case .composite:
            p010Support = [videoDataOutputA, videoDataOutputB].map {
                // With HDR off, this is capture eligibility, not a probe of
                // P010 on an SDR source. Actual output support is tested when
                // HDR has been requested and both devices have been switched.
                !dolbyVisionEnabled || Self.preferredP010Format(in:
                    $0?.availableVideoPixelFormatTypes ?? []) != nil
            }
        }
        return Self.assessHDRCapability(
            preset: preset,
            mode: mode,
            formatsA: hdrFormatCapabilities(for: camA.device),
            formatsB: hdrFormatCapabilities(for: camB.device),
            compositeP010Support: p010Support
        )
    }

    /// Refresh capture eligibility and configured output support before commit.
    /// This is not proof of Dolby Vision metadata in an exported file.
    private func refreshDolbyCapability() throws {
        guard cameraA != nil, cameraB != nil else {
            let wasAvailable = isDolbyVisionAvailable
            isDolbyVisionAvailable = false
            if dolbyVisionEnabled {
                dolbyVisionEnabled = false
                persistSettings()   // 自动关闭落盘：下次启动不再恢复开启→再关→重复弹窗
                if wasAvailable { showDegradationBanner("杜比视界当前不可用，已自动关闭") }
            }
            _ = try applyOutputCodec(useDolby: false)
            return
        }
        let assessment = currentHDRCapabilityAssessment()
        let available = assessment.isAvailable
            && (mode != .dualFiles || !modeBHEVCRejectedForHDR)
            && compositeHDRRejection == nil
        let reason = compositeHDRRejection
            ?? (modeBHEVCRejectedForHDR ? "两路当前 HDR 格式无法同时使用 HEVC" : assessment.sdrFallbackReason)
        isDolbyVisionAvailable = available
        if dolbyVisionEnabled && !available {
            dolbyVisionEnabled = false
            persistSettings()   // 自动关闭落盘：下次启动不再恢复开启→再关→重复弹窗
            showDegradationBanner("HDR 已回退普通录制：\(reason)")
            if mode == .composite {
                try restoreCompositeSDRConfiguration()
            } else if let camA = cameraA, let camB = cameraB {
                try applyFormat(device: camA.device, preset: preset)
                try applyFormat(device: camB.device, preset: preset)
            }
        }
        let codecOK = try applyOutputCodec(useDolby: dolbyVisionEnabled && available)
        // Reject a partially configured pair and restore both routes together.
        if dolbyVisionEnabled && !codecOK {
            dolbyVisionEnabled = false
            persistSettings()
            isDolbyVisionAvailable = false
            showDegradationBanner("当前输出不接受 HDR 编码设置，已回退普通录制")
            if let camA = cameraA, let camB = cameraB {
                try applyFormat(device: camA.device, preset: preset)
                try applyFormat(device: camB.device, preset: preset)
                _ = try applyOutputCodec(useDolby: false)
            }
        }
        hdrFormatDiagnostics = "\(buildHDRDiagnostics())；HDR判定：\(reason)"
        let modeBCodecLog = mode == .dualFiles ? " \(movieOutputCodecDiagnostics(label: "当前"))" : ""
        print("DCS HDR capability preset=\(preset.rawValue) mode=\(mode.rawValue) available=\(isDolbyVisionAvailable) reason=\(reason)\(modeBCodecLog)")
    }

    /// 使用公开 HEVC 编码类型；Dolby Vision 8.4 不是另一个 capture codec。
    /// 只允许在会话配置阶段（commitConfiguration 之前）调用。
    ///
    /// HDR pair preparation already verified HEVC; SDR explicitly requests it.
    private func applyOutputCodec(useDolby: Bool) throws -> Bool {
        guard mode == .dualFiles, let outA = movieOutputA, let outB = movieOutputB else { return true }
        if useDolby {
            // HDR was prepared before this call by testing a complete format pair
            // and asking both outputs for HEVC through the guarded public API.
            // Never accept a system fallback codec such as ProRes silently.
            return modeBHEVCConfiguredForHDR
        }
        for out in [outA, outB] {
            let codec: AVVideoCodecType = .hevc
            guard out.availableVideoCodecTypes.contains(codec) else {
                throw CameraError.configurationFailed("当前录像输出不支持 HEVC")
            }
            for conn in out.connections where conn.isEnabled && conn.inputPorts.first?.mediaType == .video {
                guard out.supportedOutputSettingsKeys(for: conn).contains(AVVideoCodecKey) else {
                    throw CameraError.configurationFailed("当前视频连接不接受编码格式设置")
                }
                print("DCS codec requested=\(codec.rawValue) available=\(out.availableVideoCodecTypes.map(\.rawValue)) running=\(session.isRunning) ports=\(conn.inputPorts.map { $0.sourceDeviceType?.rawValue ?? "unknown" })")
                if let reason = CaptureOutputSettingsGuard.failure(forSettings: [AVVideoCodecKey: codec], output: out, connection: conn) {
                    print("DCS codec rejected: \(reason)")
                    throw CameraError.configurationFailed("录像编码设置失败：\(reason)")
                }
            }
        }
        return true
    }

    /// 查找与当前宽高匹配、且支持目标帧率的 10-bit HDR 格式
    /// 在当前档位（尺寸+帧率）下查找设备的 HDR 采集格式
    /// -------------------------------------------------------------
    /// Capture eligibility uses public device capability flags. Prefer 10-bit
    /// 4:2:0 candidates to avoid the ProRes-oriented 4:2:2 capture path.
    ///  1. isMultiCamSupported：多摄会话只允许该子集可持续运行（Apple
    ///     文档：isMultiCamSupported=false 的格式在多摄下不可设置）；
    ///  2. supportedColorSpaces 含 .HLG_BT2020：支持 HLG/BT.2020 色域
    ///     （activeColorSpace = .HLG_BT2020 时 HDR 强制开启，Apple 文档）。
    private func findHDRFormat(for device: AVCaptureDevice,
                               width: Int32, height: Int32) -> AVCaptureDevice.Format? {
        let candidates = hdrFormats(for: device, width: width, height: height)
        return candidates.first {
            Self.movieHDRSubtypePriority(CMFormatDescriptionGetMediaSubType($0.formatDescription)) == 0
        } ?? candidates.first
    }

    /// Read the MovieFileOutput state through public AVFoundation accessors.
    /// The result is deliberately diagnostic-only: it must not influence codec
    /// selection until real-device samples establish a safe policy.
    private func movieOutputCodecDiagnostics(label: String) -> String {
        let outputs: [(CameraSlot, AVCaptureMovieFileOutput?)] = [(.a, movieOutputA), (.b, movieOutputB)]
        let observations = outputs.flatMap { slot, output -> [MovieCodecObservation] in
            guard let output else { return [] }
            return output.connections.compactMap { connection in
                guard connection.isEnabled,
                      connection.inputPorts.contains(where: { $0.mediaType == .video }) else {
                    return nil
                }
                let settings = output.outputSettings(for: connection)
                let codecValue = settings[AVVideoCodecKey]
                let effectiveCodec: String?
                if let codec = codecValue as? AVVideoCodecType {
                    effectiveCodec = codec.rawValue
                } else if let codec = codecValue as? String {
                    effectiveCodec = codec
                } else {
                    effectiveCodec = nil
                }
                return MovieCodecObservation(
                    slot: slot,
                    availableCodecs: output.availableVideoCodecTypes.map(\.rawValue).sorted(),
                    effectiveCodec: effectiveCodec,
                    hasOutputSettings: true,
                    outputSettingKeys: settings.keys.sorted(),
                    acceptsCodecSetting: output.supportedOutputSettingsKeys(for: connection)
                        .contains(AVVideoCodecKey)
                )
            }
        }
        return Self.movieCodecDiagnostic(observations, label: label)
    }

    /// 两路 HDR 格式探测摘要（真机诊断用，验证后可删）：
    /// Legacy video-HDR flags are diagnostic only; HLG capture eligibility is
    /// counted independently so it cannot silently exclude 10-bit-only formats.
    private func buildHDRDiagnostics() -> String {
        guard let camA = cameraA, let camB = cameraB else { return "镜头未就绪" }
        let dims = preset.landscapeDimensions
        func summary(_ device: AVCaptureDevice) -> String {
            let all = device.formats.count
            let multi = device.formats.filter { $0.isMultiCamSupported }.count
            let hdr = device.formats.filter { $0.isVideoHDRSupported }.count
            let candidates = hdrFormats(for: device, width: dims.width, height: dims.height)
            let subtypes = candidates.map {
                Self.fourCC(CMFormatDescriptionGetMediaSubType($0.formatDescription))
            }.joined(separator: ",")
            let active = Self.fourCC(CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription))
            return "\(device.localizedName) 共\(all)/多摄\(multi)/旧HDR标志\(hdr)/档位HLG\(candidates.count)[\(subtypes)]/当前\(active)"
        }
        // Record configured output capabilities, independently of file evidence.
        let codecDiag: String
        switch mode {
        case .dualFiles:
            let defaultValue = movieOutputDefaultCodecDiagnostics.isEmpty
                ? "模式B编码默认：未记录"
                : movieOutputDefaultCodecDiagnostics
            codecDiag = "\(defaultValue)；\(movieOutputCodecDiagnostics(label: "当前"))"
        case .composite:
            let outputs = [videoDataOutputA, videoDataOutputB].compactMap { $0 }
            let p010OK = outputs.count == 2 && outputs.allSatisfy {
                Self.preferredP010Format(in: $0.availableVideoPixelFormatTypes) != nil
            }
            codecDiag = "模式A-P010:\(p010OK ? "是" : "否")"
        }
        return "\(summary(camA.device))；\(summary(camB.device))；\(codecDiag)"
    }

    /// 刷新各档位可用性（UI 置灰依据）
    /// 降级动作统一由 ensurePresetSupported 在配置前完成（闭环）。
    private func refreshCapabilities() {
        guard let camA = cameraA, let camB = cameraB else { return }
        var availability: [ResolutionPreset: Bool] = [:]
        for p in ResolutionPreset.allCases {
            availability[p] = CameraPairProbe.shared.supportsPreset(camA.device, p)
                && CameraPairProbe.shared.supportsPreset(camB.device, p)
        }
        presetAvailability = availability
    }

    /// 当前档位在两台设备上不可用时，自动降级到最高可用档位
    /// 在 applyConfiguration 配置前调用，保证 applyFormat 一定落在可用档位上。
    private func ensurePresetSupported(for deviceA: AVCaptureDevice,
                                       and deviceB: AVCaptureDevice) {
        if CameraPairProbe.shared.supportsPreset(deviceA, preset),
           CameraPairProbe.shared.supportsPreset(deviceB, preset) {
            return
        }
        let old = preset
        guard let fallback = ResolutionPreset.bestAvailablePreset(supports: {
            CameraPairProbe.shared.supportsPreset(deviceA, $0)
                && CameraPairProbe.shared.supportsPreset(deviceB, $0)
        }) else { return }
        preset = fallback
        showDegradationBanner("当前镜头组合不支持 \(old.displayName) \(old.frameRateText)，"
                              + "已自动降级到 \(fallback.displayName) \(fallback.frameRateText)")
    }

    // MARK: - 设置持久化

    /// 设置存储键（UserDefaults）
    private enum SettingsKey {
        static let preset = "settings.preset"
        static let layout = "settings.layout"
        static let mode = "settings.mode"
        static let dolbyVision = "settings.dolbyVision"
        static let spatialAudio = "settings.spatialAudio"
        static let stabilization = "settings.stabilization"
        static let focusLock = "settings.focusLock"
        static let exposureLock = "settings.exposureLock"
        static let exposureBias = "settings.exposureBias"
        static let includeLocation = "settings.includeLocation"
        static let cameraA = "settings.cameraA"
        static let cameraB = "settings.cameraB"
    }

    /// 把全部用户可调设置写入 UserDefaults（第二次打开保留上次状态）
    private func persistSettings() {
        guard !applyingShootingPreset else { return }
        let d = UserDefaults.standard
        d.set(preset.rawValue, forKey: SettingsKey.preset)
        d.set(layout.rawValue, forKey: SettingsKey.layout)
        d.set(mode.rawValue, forKey: SettingsKey.mode)
        d.set(dolbyVisionEnabled, forKey: SettingsKey.dolbyVision)
        d.set(spatialAudioEnabled, forKey: SettingsKey.spatialAudio)
        d.set(stabilizationEnabled, forKey: SettingsKey.stabilization)
        d.set(focusLockState, forKey: SettingsKey.focusLock)
        d.set(exposureLockState, forKey: SettingsKey.exposureLock)
        d.set(exposureBias, forKey: SettingsKey.exposureBias)
        d.set(includeLocation, forKey: SettingsKey.includeLocation)
        d.set(cameraA?.id, forKey: SettingsKey.cameraA)
        d.set(cameraB?.id, forKey: SettingsKey.cameraB)
    }

    /// 启动恢复：必须在 discoverCameras() 之后调用（镜头恢复依赖可用列表）
    private func restoreSettings() {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: SettingsKey.preset),
           let v = ResolutionPreset(rawValue: raw) { preset = v }
        if let raw = d.string(forKey: SettingsKey.layout),
           let v = PreviewLayout(rawValue: raw) { layout = v }
        if let raw = d.string(forKey: SettingsKey.mode),
           let v = RecordingMode(rawValue: raw) { mode = v }
        // 杜比默认关；已开启过则恢复开启（探测不支持时 refreshDolbyCapability
        // 会自动关闭并提示）
        dolbyVisionEnabled = d.bool(forKey: SettingsKey.dolbyVision)
        // 空间音频默认开：未设置过时保持默认 true（bool(forKey:) 对未设置
        // 返回 false，会错误关闭，故用 object 判存在性）
        spatialAudioEnabled = d.object(forKey: SettingsKey.spatialAudio) as? Bool ?? true
        if let v = d.array(forKey: SettingsKey.stabilization) as? [NSNumber], v.count == 2 {
            stabilizationEnabled = v.map(\.boolValue)
        }
        if let v = d.array(forKey: SettingsKey.focusLock) as? [NSNumber], v.count == 2 {
            focusLockState = v.map(\.boolValue)
        }
        if let v = d.array(forKey: SettingsKey.exposureLock) as? [NSNumber], v.count == 2 {
            exposureLockState = v.map(\.boolValue)
        }
        if let v = d.array(forKey: SettingsKey.exposureBias) as? [NSNumber], v.count == 2 {
            exposureBias = v.map { $0.floatValue.isFinite ? $0.floatValue : 0 }
        }
        if d.object(forKey: SettingsKey.includeLocation) != nil { includeLocation = d.bool(forKey: SettingsKey.includeLocation) }
        requestLocationIfNeeded()
        if let id = d.string(forKey: SettingsKey.cameraA),
           let opt = availableCameras.first(where: { $0.id == id }) { cameraA = opt }
        if let id = d.string(forKey: SettingsKey.cameraB),
           let opt = availableCameras.first(where: { $0.id == id }) { cameraB = opt }
    }

    // MARK: - 对外设置方法（全部在非录制状态下生效）

    func setPreset(_ newValue: ResolutionPreset) {
        guard mayReconfigure, preset != newValue else { return }
        preset = newValue
        applyConfiguration()
        persistSettings()
    }

    func setLayout(_ newValue: PreviewLayout) {
        guard mayReconfigure, layout != newValue else { return }
        layout = newValue
        persistSettings()
    }

    func setMode(_ newValue: RecordingMode) {
        guard mayReconfigure, mode != newValue else { return }
        mode = newValue
        applyConfiguration()
        persistSettings()
    }

    func setDolbyVision(_ enabled: Bool) {
        guard mayReconfigure, dolbyVisionEnabled != enabled else { return }
        dolbyVisionEnabled = enabled
        applyConfiguration()
        persistSettings()
    }

    func setSpatialAudio(_ enabled: Bool) {
        guard mayReconfigure, mode == .dualFiles, spatialAudioEnabled != enabled else { return }
        spatialAudioEnabled = enabled
        // Clearing an inactive preference needs no session rebuild.
        if enabled || spatialAudioActive { applyConfiguration() }
        persistSettings()
    }

    func setStabilization(_ enabled: Bool, slot: CameraSlot) {
        guard mayReconfigure, stabilizationEnabled[slot.index] != enabled else { return }
        stabilizationEnabled[slot.index] = enabled
        applyStabilization()
        persistSettings()
    }

    /// 拍摄地点开关（打开时若未授权则立即请求一次定位权限）
    func setIncludeLocation(_ on: Bool) {
        guard (!on || captureAccessReady), !reframeCapture.suspended else { return }
        guard !orientationLocked else { return }
        includeLocation = on
        requestLocationIfNeeded(explicit: on)
        UserDefaults.standard.set(on, forKey: SettingsKey.includeLocation)
    }

    /// 更换某路镜头（先做组合校验，不支持的组合直接拒绝并提示）
    func selectCamera(_ option: CameraOption, for slot: CameraSlot) {
        guard mayReconfigure, device(for: slot)?.uniqueID != option.id else { return }
        let other = (slot == .a) ? cameraB : cameraA
        // 不能与另一路选择同一台设备（同一输入无法同时挂两路）
        if let other, option.id == other.id {
            error = .comboUnsupported("\(option.fullName) 已用于另一路，请选择其他镜头")
            return
        }
        if let other, !CameraPairProbe.shared.canUseTogether(option, other) {
            error = .comboUnsupported("\(option.fullName) + \(other.fullName)")
            return
        }
        if slot == .a { cameraA = option } else { cameraB = option }
        resetLensControls(for: slot)
        applyConfiguration()
        persistSettings()
    }

    func resetLensControls(for slot: CameraSlot) {
        focusLockState[slot.index] = false
        exposureLockState[slot.index] = false
        exposureBias[slot.index] = 0
    }

    // MARK: - 曝光（每路独立）

    /// 这些操作只改变相机参数，录制时不触发会话重配，也不修改预览连接。
    var canAdjustLensControls: Bool {
        (captureAccessReady || isRecording) && !isStarting && !isFinalizing && !reframeCapture.suspended
    }

    @discardableResult
    func setExposureBias(_ value: Float, slot: CameraSlot) -> Bool {
        guard canAdjustLensControls, let device = device(for: slot),
              let range = exposureBiasRange(for: slot), value.isFinite,
              (try? device.lockForConfiguration()) != nil else { return false }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        device.setExposureTargetBias(clamped, completionHandler: nil)
        device.unlockForConfiguration()
        if exposureBias[slot.index] != clamped {
            exposureBias[slot.index] = clamped
            if !applyingShootingPreset {
                UserDefaults.standard.set(exposureBias, forKey: SettingsKey.exposureBias)
            }
        }
        return true
    }

    /// 无法确认范围时禁用控件，不能用假定的 ±2 EV 调用硬件 API。
    func exposureBiasRange(for slot: CameraSlot) -> ClosedRange<Float>? {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return -2...2 }
        #endif
        guard let device = device(for: slot) else { return nil }
        return LensMetering.biasRange(minimum: device.minExposureTargetBias,
                                      maximum: device.maxExposureTargetBias)
    }

    func device(for slot: CameraSlot) -> AVCaptureDevice? {
        (slot == .a ? cameraA : cameraB)?.device
    }

    var visibleSlots: [CameraSlot] {
        layout == .pictureInPicture && pipFraming.primarySlot == .b ? [.b, .a] : [.a, .b]
    }

    func role(for slot: CameraSlot) -> String {
        if layout == .pictureInPicture { return pipFraming.primarySlot == slot ? "主画面" : "小窗" }
        if interfaceOrientation.isLandscape { return slot == .a ? "左侧" : "右侧" }
        return slot == .a ? "上方" : "下方"
    }

    func lensDisplayName(for slot: CameraSlot) -> String {
        if let camera = slot == .a ? cameraA : cameraB {
            return camera.position == .front ? "前置相机" : "后置\(camera.displayName)"
        }
        return lensID(for: slot).flatMap { lensName(forID: $0) } ?? "未连接"
    }

    func lensLabel(for slot: CameraSlot) -> String {
        let name = (slot == .a ? cameraA : cameraB)?.displayName ?? lensDisplayName(for: slot)
        return "\(role(for: slot)) · \(name)（\(slot.displayName)）"
    }

    private func lensID(for slot: CameraSlot) -> String? {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return slot == .a ? "preview.wide" : "preview.front" }
        #endif
        return (slot == .a ? cameraA : cameraB)?.id
    }

    func lensName(forID id: String) -> String? {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting {
            if id == "preview.wide" { return "后置广角" }
            if id == "preview.front" { return "前置相机" }
        }
        #endif
        return availableCameras.first { $0.id == id }?.displayName
    }

    // MARK: - 对焦 / 曝光锁定（每路对焦、曝光各自独立）

    // 固定焦点镜头可能始终报告 .locked，只有能切回自动模式时才显示可控锁。
    func supportsFocusLock(_ slot: CameraSlot) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return true }
        #endif
        guard let device = device(for: slot) else { return false }
        return device.isFocusModeSupported(.locked) && device.isFocusModeSupported(.continuousAutoFocus)
    }

    func supportsExposureLock(_ slot: CameraSlot) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isLensPreviewForTesting { return true }
        #endif
        guard let device = device(for: slot) else { return false }
        return device.isExposureModeSupported(.locked) && device.isExposureModeSupported(.continuousAutoExposure)
    }

    func setFocusLock(_ locked: Bool, slot: CameraSlot) {
        guard canAdjustLensControls, supportsFocusLock(slot), focusLockState[slot.index] != locked else { return }
        applyLocks(slot: slot, focus: locked, exposure: nil)
        persistSettings()
    }

    func setExposureLock(_ locked: Bool, slot: CameraSlot) {
        guard canAdjustLensControls, supportsExposureLock(slot), exposureLockState[slot.index] != locked else { return }
        applyLocks(slot: slot, focus: nil, exposure: locked)
        persistSettings()
    }

    private func updateLocks(from device: AVCaptureDevice, slot: CameraSlot) {
        // 单次自动模式会先完成一次调整，然后进入锁定；调整期间也允许再次长按解锁。
        focusLockState[slot.index] = supportsFocusLock(slot)
            && (device.focusMode == .locked || device.focusMode == .autoFocus)
        exposureLockState[slot.index] = supportsExposureLock(slot)
            && (device.exposureMode == .locked || device.exposureMode == .autoExpose)
    }

    /// 输入来自实际预览层的设备坐标。长按时优先在目标点完成一次调整后锁定。
    /// 不支持点选的通道只能锁定当前值，不支持锁定的通道继续自动调整。
    func meter(at point: CGPoint, slot: CameraSlot, holding: Bool) -> String? {
        guard canAdjustLensControls, session.isRunning, !session.isInterrupted,
              layout == .split || pipFraming.primarySlot == slot,
              LensMetering.isDevicePoint(point), let device = device(for: slot) else { return nil }
        let index = slot.index
        let release = focusLockState[index] || exposureLockState[index]
        let focus = LensMetering.Capability(
            point: device.isFocusPointOfInterestSupported,
            continuous: device.isFocusModeSupported(.continuousAutoFocus),
            single: device.isFocusModeSupported(.autoFocus),
            lock: device.isFocusModeSupported(.locked)
        ).action(holding: holding, release: release, locked: focusLockState[index])
        let exposure = LensMetering.Capability(
            point: device.isExposurePointOfInterestSupported,
            continuous: device.isExposureModeSupported(.continuousAutoExposure),
            single: device.isExposureModeSupported(.autoExpose),
            lock: device.isExposureModeSupported(.locked)
        ).action(holding: holding, release: release, locked: exposureLockState[index])

        guard focus != .unchanged || exposure != .unchanged else {
            if release { return "已锁定，长按解锁" }
            if !holding, exposureBiasRange(for: slot) != nil { return "上下滑动调曝光" }
            showDegradationBanner("\(lensLabel(for: slot))不支持\(holding ? "锁定" : "点选")")
            return nil
        }
        guard (try? device.lockForConfiguration()) != nil else {
            showDegradationBanner("\(role(for: slot))相机正忙，请重试")
            return nil
        }
        switch focus {
        case .followPoint, .lockAfterAdjusting:
            device.focusPointOfInterest = point
            device.focusMode = focus == .followPoint ? .continuousAutoFocus : .autoFocus
        case .lockCurrent: device.focusMode = .locked
        case .unlock: device.focusMode = .continuousAutoFocus
        case .unchanged: break
        }
        switch exposure {
        case .followPoint, .lockAfterAdjusting:
            device.exposurePointOfInterest = point
            device.exposureMode = exposure == .followPoint ? .continuousAutoExposure : .autoExpose
        case .lockCurrent: device.exposureMode = .locked
        case .unlock: device.exposureMode = .continuousAutoExposure
        case .unchanged: break
        }
        device.unlockForConfiguration()
        if holding {
            updateLocks(from: device, slot: slot)
            UserDefaults.standard.set(focusLockState, forKey: SettingsKey.focusLock)
            UserDefaults.standard.set(exposureLockState, forKey: SettingsKey.exposureLock)
            switch (focusLockState[index], exposureLockState[index]) {
            case (true, true): return "对焦与曝光锁定"
            case (true, false): return "对焦锁定"
            case (false, true): return "曝光锁定"
            case (false, false): return release ? "已解锁" : "未能锁定"
            }
        }
        if focus == .unchanged { return "测光" }
        if exposure == .unchanged { return "对焦" }
        return "对焦与测光"
    }

    private func applyLocks(slot: CameraSlot, focus: Bool?, exposure: Bool?) {
        let index = slot.index
        guard let device = device(for: slot) else {
            focusLockState[index] = false
            exposureLockState[index] = false
            return
        }
        let canFocus = supportsFocusLock(slot)
        let canExpose = supportsExposureLock(slot)
        // 先设置设备，再回读最终状态；获取配置锁失败时也不保留虚假的成功状态。
        defer {
            updateLocks(from: device, slot: slot)
        }
        guard (focus != nil && canFocus) || (exposure != nil && canExpose) else { return }
        guard (try? device.lockForConfiguration()) != nil else {
            showDegradationBanner("\(slot.displayName) 路相机忙，未能更新锁定设置")
            return
        }
        defer { device.unlockForConfiguration() }
        if let focus, canFocus {
            device.focusMode = focus ? .locked : .continuousAutoFocus
        }
        if let exposure, canExpose {
            device.exposureMode = exposure ? .locked : .continuousAutoExposure
        }
    }

    private func restoreDeviceCaptureStates() {
        for slot in CameraSlot.allCases {
            applyLocks(slot: slot, focus: focusLockState[slot.index], exposure: exposureLockState[slot.index])
            // 切回同一物理设备时旧 EV 可能仍在，目标值为零也必须应用。
            if !setExposureBias(exposureBias[slot.index], slot: slot) {
                let actual = device(for: slot)?.exposureTargetBias ?? 0
                exposureBias[slot.index] = actual.isFinite ? actual : 0
            }
        }
        guard !applyingShootingPreset else { return }
        UserDefaults.standard.set(focusLockState, forKey: SettingsKey.focusLock)
        UserDefaults.standard.set(exposureLockState, forKey: SettingsKey.exposureLock)
        UserDefaults.standard.set(exposureBias, forKey: SettingsKey.exposureBias)
    }

    // MARK: - 录制

    private(set) var pipFraming = PiPFraming()

    var canEditPiP: Bool {
        (captureAccessReady || captureAccess.phase == .idle) && !reframeCapture.suspended &&
            layout == .pictureInPicture && !isStarting && !isFinalizing
    }

    /// 预览立即显示。合成录制按同一采集时钟更新构图，双文件原片始终独立。
    func setPiPFraming(_ framing: PiPFraming, in canvas: CGSize, persist: Bool = false) {
        guard canEditPiP, framing.isValid, canvas.width.isFinite, canvas.height.isFinite,
              canvas.width > 0, canvas.height > 0 else { return }
        let next = framing.clamped(in: canvas)
        if next != pipFraming {
            pipFraming = next
            if isRecording && mode == .composite {
                let timestamp = session.synchronizationClock.map { CMClockGetTime($0) }
                modeARecorder.updatePiP(next, at: timestamp)
            }
        }
        if persist { next.save() }
    }

    /// 开始录制：按当前布局/方向/规格启动对应录制器
    func startRecording() {
        guard !reframeCapture.suspended, !isStarting, !applyingShootingPreset else { return }
        guard !isRecording, !isFinalizing else {
            if isFinalizing {
                // 上一段还在收尾（约 1 秒）：明确提示，避免"点了没反应"
                error = .recordingFailed("上一段视频正在保存，请稍候再录")
            }
            return
        }
        // A new attempt must show zero even while the compositor waits for its
        // first video/audio samples. Its writer-start callback starts counting
        // later; it must never be responsible for clearing the previous take.
        stopElapsedTimer()
        guard captureAccessReady, UIApplication.shared.applicationState == .active else { return }
        // 倒计时结束、按下快门或从系统设置回来时，权限可能和上一次显示时不同。
        recoverCapturePermissionsIfNeeded()
        guard captureAccessReady else { return }
        systemMonitor.refreshTemperature()
        guard !systemMonitor.startBlocked else {
            error = .recordingFailed("设备过热，降温后可重新开录")
            return
        }
        guard isMultiCamSupported, cameraA != nil, cameraB != nil else { return }
        // 会话未就绪时明确报错，避免"点了没反应"的错觉（按键必须立即有反馈）
        guard session.isRunning, !session.isInterrupted else {
            error = .recordingFailed("相机会话未就绪，请稍后重试")
            return
        }
        guard !compositeOutputIsHDR || !hdrPipelineVerified || hdrPipelineOK else {
            error = .recordingFailed("HDR 采集格式校验失败，请关闭 HDR 后重试")
            return
        }
        let storageProfile = recordingStorageProfile()
        if let reason = recordingStorage.reasonToDenyStart(profile: storageProfile) {
            error = .recordingFailed(reason)
            return
        }
        do {
            // 同时拍下两台设备各自的预览角度，直到最后一帧写完后才更新。
            applyOrientation()
            // 两路连接的方向已在上面锁定，录制起点即当前方向；
            // 录制期间不再跟随旋转（成片方向固定）。
            // 新代际：本次录制的回调只认当前 token（迟到旧回调一律忽略）
            finalizeToken += 1
            let token = finalizeToken
            switch mode {
            case .dualFiles:
                modeBRecorder.onRouteEnded = { [weak self] index, failed in
                    guard let self, self.finalizeToken == token, self.isRecording else { return }
                    let reason = failed ? "写入失败" : "提前结束"
                    self.showRecordingWarning("\(index == 0 ? "A" : "B") 路\(reason)，另一路继续录制")
                }
                modeBRecorder.onFinished = { [weak self] result in
                    self?.handleDualCompletion(result, token: token)
                }
                try modeBRecorder.start()
            case .composite:
                // 先启用两路视频 + 音频数据输出连接（source 端开始派发样本，
                // 供 ModeARecorder 帧配对 + 合成）。用 compositeVideoConnA/B
                // 精确定位 enabled 的视频连接（connection(with:) 可能返回
                // 被 constrainDataOutput 关闭的另一路连接）。
                compositeVideoConnA?.isEnabled = true
                compositeVideoConnB?.isEnabled = true
                audioDataOutput?.connection(with: .audio)?.isEnabled = true
                let target = targetOutputDimensions()
                modeARecorder.onStarted = { [weak self] in
                    guard let self, self.finalizeToken == token, self.isRecording else { return }
                    self.isStarting = false
                    self.startElapsedTimer()
                }
                modeARecorder.onPartialFinished = { [weak self] url, error in
                    self?.handleRecordingFailed(error, successURLs: [url], token: token)
                }
                modeARecorder.onFinished = { [weak self] urls in
                    self?.handleRecordingFinished(urls: urls, token: token)
                }
                modeARecorder.onError = { [weak self] err in
                    self?.handleRecordingFailed(err, token: token)
                }
                modeARecorder.onFailedOutput = { [weak self] err, url in
                    self?.handleRecordingFailed(err, failedURLs: [url], token: token)
                }
                modeARecorder.onDegraded = { [weak self] message in
                    guard let self, self.finalizeToken == token, self.isRecording else { return }
                    self.showRecordingWarning(message)
                }
                try modeARecorder.start(outputSize: target,
                                        layout: layout,
                                        audioFormat: microphoneAudioFormat(),
                                        pipComposition: pipFraming.composition,
                                        hdr: compositeOutputIsHDR,
                                        primarySlot: pipFraming.primarySlot)
            }
            isRecording = true
            isStarting = mode == .composite
            recordingStorage.start(token: token, profile: storageProfile) { [weak self] token, reason in
                guard let self, self.finalizeToken == token, self.isRecording else { return }
                self.showDegradationBanner(reason)
            }
            if !isStarting { startElapsedTimer() }
        } catch {
            stopElapsedTimer()
            disableCompositeCaptureConnections()
            syncPreviewAudioMeterIfSafe()
            self.error = (error as? CameraError) ?? .recordingFailed(error.localizedDescription)
        }
    }

    /// 停止录制（保存由录制器回调统一触发）
    /// 点按立即复位 UI（按钮/计时），成片由录制器异步收尾并保存——
    /// 修复"点停止后要空等约 1 秒才终止"的卡顿感。
    /// 收尾超时只提示，不提前复用仍在写文件的录制器。
    func stopRecording() {
        guard isRecording else { return }
        // Capture the shutter instant before UIKit/background bookkeeping.
        let stopTime = session.synchronizationClock.map { CMClockGetTime($0) }
        beginFinalizationTask()
        isFinalizing = true
        isStarting = false
        stopElapsedTimer()
        isRecording = false
        switch mode {
        case .dualFiles: modeBRecorder.stop()
        case .composite:
            let token = finalizeToken
            let connectionA = compositeVideoConnA
            let connectionB = compositeVideoConnB
            let audioConnection = audioDataOutput?.connection(with: .audio)
            // Keep capture alive until the recorder has observed both routes at
            // the requested stop PTS, then close this take's exact connections.
            modeARecorder.stop(atSourceTime: stopTime) { [weak self] in
                guard let self, self.finalizeToken == token else { return }
                connectionA?.isEnabled = false
                connectionB?.isEnabled = false
                audioConnection?.isEnabled = false
            }
        }
        let token = finalizeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.isFinalizing, self.finalizeToken == token else { return }
            self.showDegradationBanner("视频仍在收尾，请稍候；为保护文件暂不能开始下一段")
        }
    }

    /// 成片方向：竖屏时宽高对调
    private func targetOutputDimensions() -> (width: Int32, height: Int32) {
        let base = preset.landscapeDimensions
        let isPortrait = (interfaceOrientation == .portrait || interfaceOrientation == .portraitUpsideDown)
        return isPortrait ? (base.height, base.width) : base
    }

    /// 麦克风音频格式（供模式A判断"是否有麦克风"）
    /// 注意：模式A音轨的声道数以音频首帧真实 ASBD 为准（ModeARecorder 懒创建），
    /// 此处返回的实际声道数不再用于建轨，仅采样率/非 nil 用于判断有无麦克风。
    private func microphoneAudioFormat() -> (sampleRate: Double, channels: Int)? {
        guard let input = audioInput else { return nil }
        let fd = input.device.activeFormat.formatDescription
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
        return (asbd.pointee.mSampleRate, Int(asbd.pointee.mChannelsPerFrame))
    }

    /// A usable file may still have ended before the shutter was pressed.
    /// Normal stops do not wait for extra metadata or change the save path.
    private func handleDualCompletion(_ result: ModeBRecorder.CompletionResult, token: Int) {
        guard token == finalizeToken else { return }
        guard result.needsNotice else {
            handleRecordingFinished(urls: result.successURLs, token: token)
            return
        }
        // Both outputs have already finished. Keep the shutter locked only
        // while inspecting the finished files, including an unexpected end.
        beginFinalizationTask()
        isFinalizing = true
        isRecording = false
        stopElapsedTimer()
        Task { @MainActor [weak self] in
            guard self?.finalizeToken == token else { return }
            DualMovieDurations(urls: result.urls) { [weak self] values in
                guard let self, self.finalizeToken == token else { return }
                let notice = result.notice(durations: values)
                if let error = result.error {
                    self.handleRecordingFailed(error, successURLs: result.successURLs,
                                               failedURLs: result.failedURLs, token: token,
                                               notice: notice)
                } else {
                    self.handleRecordingFinished(urls: result.successURLs, token: token, notice: notice)
                }
            }.read()
        }
    }

    /// 录制完成（主线程回调）：保存到相册 + 复位状态
    /// - Parameter token: 录制代际；不等于当前 finalizeToken 的迟到回调直接忽略
    ///   （防"超时兜底复位后旧回调到达"破坏新录制状态机）
    private func handleRecordingFinished(urls: [URL], token: Int, notice: String? = nil) {
        guard token == finalizeToken else { return }
        defer { endFinalizationTask(); runNextImport() }
        disableCompositeCaptureConnections()
        stopElapsedTimer()
        isRecording = false
        isStarting = false
        isFinalizing = false
        syncPreviewAudioMeterIfSafe()
        guard !urls.isEmpty else {
            showDegradationBanner("录制时间过短，未生成可保存的视频，请稍候画面开始录制后再停止")
            return
        }
        // 保存前取"10 分钟内新鲜"的定位；requestLocationIfNeeded 异步刷新
        // 是给下一段录制预热的（外部审查 P4：先请求后立即保存会写入 nil/旧值）
        let location = includeLocation ? freshLocation() : nil
        if includeLocation { requestLocationIfNeeded() }
        let locationMissing = includeLocation && location == nil
        saveFinishedVideos(urls, location: location) { [weak self] savedURLs, failedURLs in
            guard let self else { return }
            let detail = notice.map { $0 + "。" } ?? ""
            let prefix = (self.isRecording ? "上一段视频：" : "") + detail
            let missing = urls.count - savedURLs.count - failedURLs.count
            if missing > 0 {
                self.reportSaveProblem(Self.recordingFailureMessage(
                    description: detail + "\(missing) 段录制文件已不存在，无法保存",
                    savedCount: savedURLs.count, pendingCount: failedURLs.count))
            } else if failedURLs.isEmpty {
                self.showDegradationBanner(prefix + "已保存 \(savedURLs.count) 段视频到相册"
                    + (locationMissing ? "（本段未获取到拍摄地点，未写入）" : ""))
            } else if savedURLs.isEmpty {
                self.reportSaveProblem(detail +
                    "视频尚未存入相册，已保留在“待保存视频”，可重试保存或导出")
            } else {
                self.showDegradationBanner(
                    prefix + "已保存 \(savedURLs.count) 段；另有 \(failedURLs.count) 段保留在“待保存视频”")
            }
        }
    }

    /// 录制失败收尾：先保存一路可能已成功的文件，再上报错误
    /// - Parameters:
    ///   - successURLs: 已成功完成的文件（保存到相册后删除临时文件）
    ///   - failedURLs: 失败文件；现存文件移到恢复目录并提供导出/删除入口。
    private func handleRecordingFailed(_ err: Error,
                                       successURLs: [URL] = [],
                                       failedURLs: [URL] = [],
                                       token: Int? = nil,
                                       notice: String? = nil) {
        // 录制器回调带代际：不等于当前 finalizeToken 的迟到回调忽略；
        // runtimeError 通知等系统事件不带 token（token = nil）总是处理。
        if let token, token != finalizeToken { return }
        defer { endFinalizationTask(); runNextImport() }
        disableCompositeCaptureConnections()
        stopElapsedTimer()
        isRecording = false
        isStarting = false
        isFinalizing = false
        syncPreviewAudioMeterIfSafe()
        // Retain every existing failed output for explicit export/deletion.
        let recoverableFailures = retainPendingVideos(failedURLs)
        let reason = (notice.map { $0 + "。" } ?? "") + err.localizedDescription
        // Save playable completed portions before reporting their real outcome.
        if !successURLs.isEmpty {
            let location = includeLocation ? freshLocation() : nil
            if includeLocation { requestLocationIfNeeded() }   // 为下一段录制预热定位
            saveFinishedVideos(successURLs, location: location) { [weak self] savedURLs, savedFailed in
                guard let self else { return }
                let missing = successURLs.count - savedURLs.count - savedFailed.count
                let detail = reason + (missing > 0 ? "；\(missing) 段文件无法找到" : "")
                self.reportSaveProblem(Self.recordingFailureMessage(
                    description: detail, savedCount: savedURLs.count,
                    pendingCount: savedFailed.count + recoverableFailures.count))
            }
            return
        }
        error = .recordingFailed(Self.recordingFailureMessage(
            description: reason, savedCount: 0,
            pendingCount: recoverableFailures.count))
    }

    static func recordingFailureMessage(description: String, savedCount: Int, pendingCount: Int) -> String {
        // A writer may report a capture failure after successfully finalizing
        // part of a take. Never repeat a blanket "not saved" claim in that case.
        let detail = savedCount > 0
            ? description.replacingOccurrences(of: "本段未保存", with: "录制提前结束")
                .replacingOccurrences(of: "本段未能保存", with: "录制提前结束")
            : description
        var message = detail
        if savedCount > 0 { message += "；已有 \(savedCount) 段可用视频保存到相册" }
        if pendingCount > 0 { message += "；另有 \(pendingCount) 段保留在“待保存视频”，可重试或导出" }
        return message
    }

    private func reportSaveProblem(_ message: String) {
        if isRecording || isFinalizing {
            showDegradationBanner("上一段视频：\(message)")
        } else {
            error = .recordingFailed(message)
        }
    }

    private func disableCompositeCaptureConnections() {
        guard mode == .composite else { return }
        compositeVideoConnA?.isEnabled = false
        compositeVideoConnB?.isEnabled = false
        audioDataOutput?.connection(with: .audio)?.isEnabled = false
    }

    @discardableResult
    private func retainPendingVideos(_ urls: [URL]) -> [URL] {
        let retained = RecordingRecoveryStore.preserve(urls)
        pendingVideoURLs = Array(Set(pendingVideoURLs + retained))
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        RecordingRecoveryStore.remember(pendingVideoURLs)
        return retained
    }

    private func saveFinishedVideos(_ urls: [URL], location: CLLocation?,
                                    completion: @escaping ([URL], [URL]) -> Void) {
        let generation = locationPolicy.generation
        let retained = retainPendingVideos(urls)
        guard !retained.isEmpty else { completion([], []); return }
        // One Photos transaction at a time across *all* takes. A large, broken
        // or missing movie cannot prevent the remaining files from being tried.
        savingVideoURLs.formUnion(retained)
        var saved: [URL] = []
        var failed: [URL] = []
        for url in retained {
            importJobs.append { [weak self] in
                guard let self else { return }
                self.importingVideo = url
                let finish: (Bool) -> Void = { [weak self] success in
                    guard let self else { return }
                    if success {
                        saved.append(url)
                        self.removeImportedCopy(url)
                    } else {
                        failed.append(url)
                    }
                    self.savingVideoURLs.remove(url)
                    self.importingVideo = nil
                    self.recordingStorage.updateImportReservation(0)
                    if saved.count + failed.count == retained.count {
                        completion(saved, failed)
                    }
                    DispatchQueue.main.async { [weak self] in self?.runNextImport() }
                }
                guard self.recordingStorage.canImport(url) else { finish(false); return }
                PhotoLibrarySaver.saveVideos(at: [url], locationProvider: { [weak self] in
                    guard let self, let location else { return nil }
                    self.synchronizeLocationConsent()
                    return self.locationPolicy.permitted(location, generation: generation)
                }) { imported, _ in
                    finish(imported.contains(url))
                }
            }
        }
        runNextImport()
    }

    private func runNextImport() {
        // Do not launch another Photos copy during the next recording. The
        // current copy's budget is released separately as soon as it finishes.
        guard importingVideo == nil, !isRecording, !isFinalizing else { return }
        guard !importJobs.isEmpty else { refreshRecordingStorageEstimate(); return }
        let job = importJobs.removeFirst()
        job()
    }

    private func removeImportedCopy(_ url: URL) {
        alreadySavedVideoURLs.insert(url)
        RecordingRecoveryStore.rememberSavedLocalCopies(alreadySavedVideoURLs)
        do {
            try FileManager.default.removeItem(at: url)
            pendingVideoURLs.removeAll { $0 == url }
            alreadySavedVideoURLs.remove(url)
            RecordingRecoveryStore.remember(pendingVideoURLs)
            RecordingRecoveryStore.rememberSavedLocalCopies(alreadySavedVideoURLs)
        } catch {
            showDegradationBanner("视频已存入相册；本地副本仍保留，可在“待保存视频”中导出或删除")
        }
    }

    var canManagePendingVideos: Bool { !isSavingVideos && !orientationLocked && !reframeCapture.suspended }

    func retryPendingVideoSaves(only selected: URL? = nil, report: ((String) -> Void)? = nil) {
        guard !isSavingVideos, !reframeCapture.suspended else { return }
        guard !orientationLocked else {
            showDegradationBanner("请先结束录制，再重试保存待存视频")
            return
        }
        pendingVideoURLs = pendingVideoURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        let urls = Self.videosEligibleForRetry(pendingVideoURLs, alreadySaved: alreadySavedVideoURLs)
            .filter { selected == nil || selected == $0 }
        guard !urls.isEmpty else { report?("没有可以重试的视频"); return }
        saveFinishedVideos(urls, location: nil) { [weak self] saved, _ in
            let message = saved.count == urls.count
                ? "已保存 \(saved.count) 段视频到相册"
                : "已保存 \(saved.count) 段，另有 \(urls.count - saved.count) 段未保存。请检查空间、文件或相册权限"
            self?.showDegradationBanner(message)
            report?(message)
        }
    }

    func discardPendingVideo(_ url: URL) {
        guard canManagePendingVideos, pendingVideoURLs.contains(url) else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            pendingVideoURLs.removeAll { $0 == url }
            alreadySavedVideoURLs.remove(url)
            RecordingRecoveryStore.remember(pendingVideoURLs)
            RecordingRecoveryStore.rememberSavedLocalCopies(alreadySavedVideoURLs)
        } catch {
            self.error = .recordingFailed("无法删除本地视频：\(error.localizedDescription)")
        }
    }

    static func videosEligibleForRetry(_ urls: [URL], alreadySaved: Set<URL>) -> [URL] {
        urls.filter { !alreadySaved.contains($0) }
    }

    private func startElapsedTimer() {
        recordingElapsed = 0
        elapsedTimer?.invalidate()
        let token = finalizeToken
        writingProgress = RecordingProgress(token: token)
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.finalizeToken == token, self.isRecording, !self.isStarting else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.recordingElapsed = max(0, now - started)
            self.pollWritingProgress(at: now, token: token)
        }
        elapsedTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Monitoring is strictly observational. A late reading, a slow writer or a
    /// silent microphone must never stop the session or reconfigure a connection.
    private func pollWritingProgress(at now: TimeInterval, token: Int) {
        guard writingProgress?.shouldPoll(at: now) == true else {
            if recordingProgressHint != writingProgress?.hint { recordingProgressHint = writingProgress?.hint }
            return
        }
        let receive: (RecordingProgress.Snapshot) -> Void = { [weak self] snapshot in
            guard let self, self.finalizeToken == token, self.isRecording,
                  !self.isStarting, !self.isFinalizing else { return }
            self.writingProgress?.accept(snapshot, for: token, at: ProcessInfo.processInfo.systemUptime)
            self.recordingProgressHint = self.writingProgress?.hint
        }
        switch mode {
        case .composite: modeARecorder.readProgress(receive)
        case .dualFiles: modeBRecorder.readProgress(receive)
        }
    }

    private func stopElapsedTimer() {
        writingProgress = nil
        recordingProgressHint = nil
        if degradationBanner == recordingWarning { degradationBanner = nil }
        recordingWarning = nil
        recordingStorage.stop()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingElapsed = 0
    }

    func refreshRecordingStorageEstimate() {
        guard !isRecording, !isFinalizing else { return }
        recordingStorage.refresh(profile: recordingStorageProfile())
    }

    private func recordingStorageProfile() -> RecordingStorageProfile {
        let dimensions = preset.landscapeDimensions
        let outputs: [RecordingStorageOutput]
        if mode == .composite {
            let rate: Int64 = preset == .uhd30 ? 35_000_000 : 12_000_000
            outputs = [.init(width: Int(dimensions.width), height: Int(dimensions.height),
                             fps: preset.fps, codec: "hvc1", videoBitRate: rate,
                             explicitBitRate: true, estimatedAudioBitRate: 128_000,
                             audioWriteBudget: 16_000)]
        } else {
            let audioFormat = microphoneAudioFormat()
            let channels = max(audioFormat?.channels ?? 2, spatialAudioEnabled ? 6 : 2)
            let pcmBudget = RecordingStoragePolicy.boundedBytes((audioFormat?.sampleRate ?? 48_000)
                * Double(channels) * 4)
            func budget(_ output: AVCaptureMovieFileOutput?, camera: CameraOption?) -> RecordingStorageOutput {
                let connection = output?.connections.first {
                    $0.isEnabled && $0.inputPorts.contains { $0.mediaType == .video }
                }
                let settings = connection.flatMap { output?.outputSettings(for: $0) } ?? [:]
                let codecValue = settings[AVVideoCodecKey]
                let codec = (codecValue as? AVVideoCodecType)?.rawValue
                    ?? (codecValue as? String) ?? output?.availableVideoCodecTypes.first?.rawValue ?? "unknown"
                let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
                let bitrate = (compression?[AVVideoAverageBitRateKey] as? NSNumber)?.int64Value
                let size = camera.map { CMVideoFormatDescriptionGetDimensions($0.device.activeFormat.formatDescription) }
                return .init(width: Int(size?.width ?? dimensions.width),
                             height: Int(size?.height ?? dimensions.height), fps: preset.fps,
                             codec: codec, videoBitRate: bitrate, explicitBitRate: false,
                             estimatedAudioBitRate: 1_000_000, audioWriteBudget: max(2 * 1_048_576, pcmBudget))
            }
            outputs = [budget(movieOutputA, camera: cameraA), budget(movieOutputB, camera: cameraB)]
        }
        return .init(outputs: outputs, importReservation: importReservation())
    }

    private func importReservation() -> Int64 {
        guard let url = importingVideo else { return 0 }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return max(0, size)
    }

    // MARK: - 系统监控（高温/内存）

    var pressureHint: String? {
        switch systemMonitor.thermalLevel {
        case .critical:
            return isRecording ? "设备过热，系统可能中断拍摄" : "设备过热，降温后可重新开录"
        case .warning: return "设备温度偏高，请注意散热"
        case .normal: break
        }
        switch systemMonitor.memoryLevel {
        case .critical: return "内存不足，系统可能中断拍摄"
        case .warning: return "设备内存紧张"
        case .normal: return nil
        }
    }

    private func showRecordingWarning(_ text: String) {
        recordingWarning = text
        degradationBanner = text
    }

    private func showDegradationBanner(_ text: String) {
        guard !applyingShootingPreset else { return }
        degradationBanner = text
        // 4 秒后自动消失
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if let self, self.degradationBanner == text {
                self.degradationBanner = self.recordingWarning
            }
        }
    }

    // MARK: - 应用事件

    /// 通知观察者 token 数组（deinit 统一移除，避免悬挂回调）
    private var observationTokens: [NSObjectProtocol] = []

    /// Request a short grace period only to finalize an existing movie. It
    /// neither authorizes background capture nor cancels a writer on expiry.
    private func beginFinalizationTask() {
        guard finalizeToken > 0, finalizationTask == .invalid else { return }
        let token = finalizeToken
        finalizationTask = UIApplication.shared.beginBackgroundTask(withName: "FinishRecording") { [weak self] in
            guard let self, self.finalizeToken == token else { return }
            self.endFinalizationTask()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.finalizeToken == token else { return }
            self.endFinalizationTask()
        }
    }

    private func endFinalizationTask() {
        guard finalizationTask != .invalid else { return }
        let task = finalizationTask
        finalizationTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func observeAppEvents() {
        // UI lifecycle events alone never end an active recording.
        observationTokens.append(
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                guard self?.reframeCapture.suspended != true else { return }
                self?.microphoneMeter.stop()
                self?.syncPreviewAudioMeterIfSafe()
            })
        observationTokens.append(
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.reframeCapture.suspended {
                    self.resumeIdlePreviewIfNeeded()
                    return
                }
                let previouslyReady = self.captureAccessReady
                self.recoverCapturePermissionsIfNeeded()
                guard previouslyReady && self.captureAccessReady else { return }
                self.syncPreviewAudioMeterIfSafe()
                self.startMicrophoneMeter()
            })
        observationTokens.append(
            NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                                   object: session, queue: .main) { [weak self] _ in
                guard self?.reframeCapture.suspended != true else { return }
                self?.syncPreviewAudioMeterIfSafe()
            })
        // Returning to the foreground can precede the session's restart.
        // Defer the read until AVFoundation has finished posting its event.
        observationTokens.append(
            NotificationCenter.default.addObserver(forName: AVCaptureSession.didStartRunningNotification,
                                                   object: session, queue: nil) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in self?.syncPreviewAudioMeterIfSafe() }
            })
        // 会话被中断（如来电）→ 停止并保存
        observationTokens.append(
            NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                                   object: session, queue: .main) { [weak self] note in
                guard let self, self.isRecording, self.session.isInterrupted else { return }
                // 通知 userInfo 键名（Objective-C 常量，Swift 未暴露为静态成员，直接用字符串字面量）
                if let reason = (note.userInfo?["AVCaptureSessionInterruptionReasonKey"] as? NSNumber)?.intValue,
                   reason == AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue {
                    self.showDegradationBanner("系统中断了录音，正在保存已有视频")
                } else {
                    self.showDegradationBanner("系统中断了双摄采集，正在保存已有视频")
                }
                self.stopRecording()
            })
    }

    @ObservationIgnored private var runtimeErrorObserver: NSObjectProtocol?

    /// 预设试配和回滚复用同一 AVCaptureSession。旧配置排队中的错误不能影响新预览或下一段录制。
    private func observeRuntimeErrors(for attempt: UUID) {
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] note in
            guard let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError else { return }
            DispatchQueue.main.async {
                guard let self, self.configurationID == attempt, !self.reframeCapture.suspended,
                      !self.isFinalizing else { return }
                if self.session.isRunning && !self.session.isInterrupted {
                    if self.isRecording { self.showDegradationBanner("采集异常，仍在录制，请检查画面与声音") }
                } else {
                    self.abortActiveRecording(err)
                }
            }
        }
    }

    private func abortActiveRecording(_ error: Error) {
        guard isRecording || isFinalizing else {
            self.error = .configurationFailed(error.localizedDescription)
            return
        }
        beginFinalizationTask()
        isRecording = false
        isFinalizing = true
        isStarting = false
        stopElapsedTimer()
        switch mode {
        case .composite:
            compositeVideoConnA?.isEnabled = false
            compositeVideoConnB?.isEnabled = false
            audioDataOutput?.connection(with: .audio)?.isEnabled = false
            modeARecorder.abort(error: error)
        case .dualFiles:
            modeBRecorder.abort(error: error)
        }
    }

    /// 释放时停止会话并移除全部通知观察者
    deinit {
        let task = finalizationTask
        if task != .invalid {
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
        session.stopRunning()
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
        for token in observationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

// MARK: - 命名拍摄预设

extension CameraManager {
    var shootingConfiguration: ShootingConfiguration? {
        guard let a = lensID(for: .a), let b = lensID(for: .b) else { return nil }
        return ShootingConfiguration(cameraAID: a, cameraBID: b,
                                     preset: preset, layout: layout, mode: mode, hdr: dolbyVisionEnabled,
                                     spatialAudio: spatialAudioEnabled, stabilizeA: stabilizationEnabled[0],
                                     stabilizeB: stabilizationEnabled[1], framing: pipFraming)
    }

    private func cameras(for target: ShootingConfiguration) throws -> (CameraOption, CameraOption) {
        guard target.isValid else { throw ShootingPresetError.invalidData }
        guard let a = availableCameras.first(where: { $0.id == target.cameraAID }),
              let b = availableCameras.first(where: { $0.id == target.cameraBID }) else {
            throw ShootingPresetError.missingCamera
        }
        guard CameraPairProbe.shared.canUseTogether(a, b) else { throw ShootingPresetError.incompatiblePair }
        for device in [a.device, b.device] {
            guard CameraPairProbe.shared.supportsPreset(device, target.preset) else {
                throw ShootingPresetError.unsupportedResolution
            }
            if target.hdr {
                let size = target.preset.landscapeDimensions
                let formats = hdrFormats(for: device, width: size.width, height: size.height, fps: target.preset.fps)
                guard formats.contains(where: { format in
                    target.mode == .composite
                    || Self.isMovieHDRSubtypeEligible(CMFormatDescriptionGetMediaSubType(format.formatDescription))
                }) else { throw ShootingPresetError.unsupportedHDR }
            }
        }
        return (a, b)
    }

    private func assign(_ settings: ShootingConfiguration, cameras: (CameraOption, CameraOption)) {
        cameraA = cameras.0
        cameraB = cameras.1
        preset = settings.preset
        layout = settings.layout
        mode = settings.mode
        dolbyVisionEnabled = settings.hdr
        spatialAudioEnabled = settings.spatialAudio
        stabilizationEnabled = [settings.stabilizeA, settings.stabilizeB]
        pipFraming = settings.framing
    }

    private func updatePresetSession(rebuild: Bool) throws {
        if rebuild {
            if let failure = configureSession() { throw failure }
        } else {
            applyStabilization()
        }
        guard session.isRunning, !session.isInterrupted, previewConnA != nil, previewConnB != nil,
              activeVideoConnA != nil, activeVideoConnB != nil else { throw ShootingPresetError.sessionUnavailable }
    }

    /// 在同一次主线程调用内切换整套设置。预检失败不动原会话，实际建连失败才回滚。
    func applyShootingPreset(_ value: ShootingPreset, countingDown: Bool) throws {
        guard !orientationLocked, !countingDown, !applyingShootingPreset,
              !reframeCapture.suspended else { throw ShootingPresetError.busy }
        let target = value.configuration
        let lenses = try cameras(for: target)
        guard session.isRunning, !session.isInterrupted, let before = shootingConfiguration,
              let oldA = cameraA, let oldB = cameraB else { throw ShootingPresetError.sessionUnavailable }
        let oldControls = (focusLockState, exposureLockState, exposureBias)
        let rebuild = target.needsSessionChange(from: before)
        applyingShootingPreset = true
        defer { applyingShootingPreset = false }
        try target.apply {
            if oldA.id != lenses.0.id { resetLensControls(for: .a) }
            if oldB.id != lenses.1.id { resetLensControls(for: .b) }
            assign(target, cameras: lenses)
            try updatePresetSession(rebuild: rebuild)
            return shootingConfiguration
        } restore: {
            assign(before, cameras: (oldA, oldB))
            (focusLockState, exposureLockState, exposureBias) = oldControls
            try updatePresetSession(rebuild: rebuild)
            try before.checkApplied(shootingConfiguration)
        }
        applyingShootingPreset = false
        persistSettings()
        pipFraming.save()
        var notices: [String] = []
        if mode == .dualFiles, spatialAudioEnabled, !isSpatialAudioAvailable {
            notices.append("当前输入不支持空间音频")
        }
        if (stabilizationEnabled[0] && activeVideoConnA?.isVideoStabilizationSupported != true)
            || (stabilizationEnabled[1] && activeVideoConnB?.isVideoStabilizationSupported != true) {
            notices.append("部分镜头不支持防抖")
        }
        showDegradationBanner((["已应用「\(value.name)」"] + notices).joined(separator: "，"))
    }
}

// MARK: - 双片重构时让出空闲的采集资源

extension CameraManager {
    func beginReframeEditor(countingDown: Bool) -> Bool {
        guard !applyingShootingPreset,
              reframeCapture.begin(running: session.isRunning, captureBusy: orientationLocked,
                                   saving: isSavingVideos, countdown: countingDown) else { return false }
        configurationID = UUID() // 取消旧预览重试和排队的错误
        microphoneMeter.stop()
        if reframeCapture.shouldRestart {
            editorSessionQueue.async { [session] in session.stopRunning() }
        }
        return true
    }

    func endReframeEditor() {
        reframeCapture.close()
        resumeIdlePreviewIfNeeded()
    }

    func resumeIdlePreviewIfNeeded() {
        guard reframeCapture.requestResume(active: UIApplication.shared.applicationState == .active,
                                           captureBusy: orientationLocked) else { return }
        let restart = reframeCapture.shouldRestart && captureAccessReady
        editorSessionQueue.async { [weak self, session] in
            if restart, !session.isRunning,
               AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
               AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                session.startRunning()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reframeCapture.finishResume(active: UIApplication.shared.applicationState == .active)
                guard !self.reframeCapture.suspended, !self.orientationLocked else { return }
                let previouslyReady = self.captureAccessReady
                self.recoverCapturePermissionsIfNeeded()
                guard previouslyReady && self.captureAccessReady else { return }
                if self.deferredConfiguration {
                    self.deferredConfiguration = false
                    self.applyConfiguration()
                    return
                }
                self.observeRuntimeErrors(for: self.configurationID)
                self.applyOrientation()
                self.syncPreviewAudioMeterIfSafe()
                self.startMicrophoneMeter()
                if restart && !self.session.isRunning && !self.session.isInterrupted {
                    self.error = .configurationFailed("未能恢复双摄预览，请重新选择镜头")
                }
            }
        }
    }
}
