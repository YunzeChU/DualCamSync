import AVFoundation
import SwiftUI
import UIKit

/// CameraView 的 UI 状态容器。
/// 修复：iOS 26.6.1 真机上，普通 @State 变化（ui.showingFunction / PiP 构图）
/// 在初始态**不触发子树重算**（实测：点功能键 FUN 保持 0、面板不展开；
/// 拖动小窗构图已写入但画面不动；第一次点录制键触发 isRecording
/// 刷新后一切"一次性补上"）。而 @State 包装的 @Observable 属性变化
/// **可靠触发刷新**（camera.isRecording 从始至终正常）。因此 UI 状态
/// 全部迁入 @Observable，走已验证可靠的刷新通道。
@Observable
final class CameraUIState {
    var showingFunction = false
    var showingSettings = false
    var showingPendingRecordings = false
    var showingReframe = false
    let meteringInput = MeteringInput()
    let shutterContacts = ShutterContactHistory()
    let assists: ShootingAssists
    var countdown = ShutterCountdown()
    @ObservationIgnored var controls: CaptureControlLayout?
    var compactOverride: Bool?

    init(assists: ShootingAssists = ShootingAssists()) { self.assists = assists }
}

/// 主界面：双摄预览 + 液态玻璃控制层
/// -------------------------------------------------------------
/// 结构仿 iPhone 原生相机（竖屏底部三键 / 横屏右侧三键）：
///  - 底层：双相机实时预览（分屏 / 画中画，默认画中画）
///  - 上层：液态玻璃控件：功能键 / 录制键 / 设置键 + 录制中红色计时
///  - 功能键 → 功能面板：镜头A/B、布局、录制模式、分辨率（二级菜单）
///  - 设置键 → 设置面板：AE/AF锁定、杜比视界HDR、空间音频、防抖、曝光补偿
///
/// 本轮修复要点：
///  1. 界面极简为 3 个按钮（用户要求"越少越好"）；
///  2. 预览层纯显示、不拦截触摸（修复按键点不动/不灵敏）；
///  3. 预览布局用稳定结构，旋转/切布局不重建容器（修复黑屏）；
///  4. 移除预览画面上的镜头角标（用户认为多余、占空间）。
struct CameraView: View {
    let appDelegate: AppDelegate
    @State private var camera: CameraManager
    @Environment(\.scenePhase) private var scenePhase

    /// UI 状态（@Observable 通道：iOS 26.6.1 真机普通 @State 不触发刷新，
    /// 见 CameraUIState 注释；面板开关与小窗位置必须走可靠通道）
    @State private var ui: CameraUIState

    init(appDelegate: AppDelegate) {
        self.appDelegate = appDelegate
        _camera = State(initialValue: CameraManager())
        _ui = State(initialValue: CameraUIState())
    }

    #if DEBUG && targetEnvironment(simulator)
    private var testInsets: UIEdgeInsets?
    private var testScene: ((CameraSlot) -> AnyView)?

    init(previewing camera: CameraManager, ui: CameraUIState, insets: UIEdgeInsets,
         scene: @escaping (CameraSlot) -> AnyView) {
        appDelegate = AppDelegate()
        _camera = State(initialValue: camera)
        _ui = State(initialValue: ui)
        testInsets = insets
        testScene = scene
    }
    #endif

    private var simulated: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return testScene != nil
        #else
        return false
        #endif
    }

    private var presentingPanel: Bool { ui.showingFunction || ui.showingSettings }

    private var compact: Bool {
        camera.isRecording && (ui.compactOverride ?? ui.assists.compact)
    }

    var body: some View {
        let request = ui.countdown.requestID
        GeometryReader { geo in
            let insets = windowInsets
            let controls = CaptureControlLayout(size: geo.size, bottomInset: insets.bottom, rightInset: insets.right)
            let canvas = controls.canvas
            let layout = CapturePanelLayout(size: geo.size, insets: insets, recording: camera.isRecording)
            ZStack {
                Color.black.ignoresSafeArea()

                // 底层：双摄预览（稳定结构，旋转不重建容器）
                previewArea(controls: controls)
                    .allowsHitTesting(!presentingPanel && !simulated)
                    .accessibilityHidden(presentingPanel || !camera.captureAccessReady)
                if !compact && camera.captureAccessReady && !presentingPanel && !ui.showingReframe {
                    ShootingGuides(orientation: camera.interfaceOrientation,
                                   motionEnabled: !simulated && scenePhase == .active && !ui.showingPendingRecordings)
                        .frame(width: canvas.width, height: canvas.height)
                        .position(x: canvas.midX, y: canvas.midY)
                        .allowsHitTesting(false)
                }
                if ui.countdown.active {
                    CountdownDisplay(remaining: ui.countdown.remaining)
                }

                // 上层：三键控制层（竖屏底部横排 / 横屏右侧竖排）
                controlOverlay(controls)
                    .zIndex(11)

                // 录制中红色计时（顶部居中）
                recordingTimerView()

                if !presentingPanel {
                    if let issue = camera.missingPermissionSummary, !camera.isRecording {
                        permissionNotice(issue, isLandscape: controls.landscape)
                    } else if camera.captureAccessReady || camera.isRecording {
                        cameraStatus(controls: controls, height: geo.size.height)
                    }
                }

                if !camera.pendingVideoURLs.isEmpty && !compact && !presentingPanel {
                    pendingRecordingsButton()
                        .zIndex(8)
                }

                // 两个面板共用一套尺寸和遮罩。真机初启不依赖过渡动画完成才能点击。
                if presentingPanel {
                    layout.shade
                        .contentShape(Rectangle())
                        .onTapGesture { dismissAllPanels() }
                        .accessibilityHidden(true)
                        .zIndex(9)
                    Group {
                        if ui.showingFunction {
                            FunctionPanel(controls: controls, countingDown: ui.countdown.active,
                                          onReframe: presentReframe, onDismiss: dismissAllPanels) {
                                camera.setPiPFraming(controls.settled(PiPFraming()), in: canvas.size, persist: true)
                                dismissAllPanels()
                            }
                        } else {
                            SettingsPanel(countingDown: ui.countdown.active, onDismiss: dismissAllPanels)
                        }
                    }
                    .frame(width: layout.frame.width, height: layout.frame.height)
                    .position(x: layout.frame.midX, y: layout.frame.midY)
                    .zIndex(10)
                }
            }
            .allowsHitTesting(!camera.reframeCapture.suspended && !simulated)
            .onChange(of: controls, initial: true) { _, placement in
                ui.controls = placement
                settlePiP(in: placement)
            }
            .onChange(of: camera.canEditPiP) { _, editable in
                if editable { settlePiP(in: controls) }
            }
            .animation(.spring(response: 0.38, dampingFraction: 0.85), value: ui.showingFunction)
            .animation(.spring(response: 0.38, dampingFraction: 0.85), value: ui.showingSettings)
            .animation(.snappy, value: camera.degradationBanner)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        // 直到两路都完成封装才能解锁，防止尾帧突然改变方向。
        .background {
            if !simulated {
                OrientationLockView(appDelegate: appDelegate,
                    lockedOrientation: camera.orientationLocked ? camera.interfaceOrientation : nil)
                if !ui.showingReframe && !ui.showingPendingRecordings {
                    CaptureContactObserver(history: ui.shutterContacts)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .onAppear {
            guard !simulated else { return }
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            camera.start()
            syncOrientation()
        }
        .onDisappear {
            guard !simulated else { return }
            ui.countdown.cancel()
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        .task(id: request) {
            if let request { await runCountdown(request) }
        }
        .onChange(of: camera.isRecording) { _, _ in
            ui.compactOverride = nil
            ui.countdown.cancel()
        }
        .onChange(of: camera.previewGeneration) { _, _ in ui.countdown.cancel() }
        .onChange(of: camera.error != nil) { _, hasError in
            if hasError { ui.countdown.cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification,
                                                         object: camera.session)) { _ in ui.countdown.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.didStopRunningNotification,
                                                         object: camera.session)) { _ in ui.countdown.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // 通知到达时 effectiveGeometry.interfaceOrientation 可能还是旧值
            // （横屏 180° 翻转等场景：geo.size 不变不触发 onChange，通知若
            // 在几何更新前同步会读到翻转前的方向 → 画面看起来"倒 180°"）。
            // 延迟到几何更新后再读，取到准确方向。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                syncOrientation()
            }
        }
        // 录制停止后强制重同步一次：录制中 OrientationLockView 锁方向，
        // 停止后屏幕方向可能已变，预览角度需要跟着刷新
        .onChange(of: camera.orientationLocked) { _, locked in
            if !locked { syncOrientation() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard !simulated else { return }
            // 单凭应用失焦或进入后台无法判断相机是否已中断。
            if newPhase == .active {
                camera.recoverCapturePermissionsIfNeeded()
                camera.resumeIdlePreviewIfNeeded()
                camera.systemMonitor.refreshTemperature()
                syncOrientation()
            } else {
                ui.shutterContacts.invalidate()
                ui.countdown.cancel()
            }
        }
        .alert("提示", isPresented: Binding(
            get: { camera.error != nil },
            set: { if !$0 { camera.error = nil } }
        ), presenting: camera.error) { _ in
            Button("好") {}
        } message: { err in
            Text([err.errorDescription, err.recoverySuggestion]
                .compactMap { $0 }
                .joined(separator: "\n"))
        }
        .sheet(isPresented: Binding(
            get: { ui.showingPendingRecordings },
            set: { ui.showingPendingRecordings = $0 }
        )) {
            PendingRecordingsView(camera: camera)
        }
        .fullScreenCover(isPresented: Binding(
            get: { ui.showingReframe }, set: { ui.showingReframe = $0 }
        ), onDismiss: { camera.endReframeEditor() }) {
            ReframeEditorView()
        }
        .environment(camera)
        .environment(ui.assists)
    }

    private func presentReframe() {
        guard scenePhase == .active, !ui.showingPendingRecordings,
              camera.beginReframeEditor(countingDown: ui.countdown.active) else { return }
        ui.meteringInput.cancel()
        dismissAllPanels()
        ui.showingReframe = true
    }

    /// 收起所有弹出面板（统一弹簧动画，保持原生手感）
    private func dismissAllPanels() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            ui.showingFunction = false
            ui.showingSettings = false
        }
    }

    // MARK: - 方向同步

    /// 同步界面方向给相机层
    /// 用 **windowScene.interfaceOrientation**（界面方向）而非 UIDevice.orientation
    /// （物理方向）：物理方向含 faceUp/faceDown，且 Info.plist 不支持倒置时，
    /// 物理倒置会被识别成 .portraitUpsideDown，出现"界面还是竖屏、预览被转 270°"
    /// 的不一致。这里只映射工程实际支持的三个方向。
    private func syncOrientation() {
        guard !simulated else { return }
        // iOS 26 中 UIWindowScene.interfaceOrientation 已弃用，改用 effectiveGeometry
        let raw = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.effectiveGeometry.interfaceOrientation.rawValue
            ?? UIInterfaceOrientation.portrait.rawValue
        var interface = UIInterfaceOrientation(rawValue: raw) ?? .portrait
        if interface == .portraitUpsideDown { interface = .portrait } // 不支持倒置
        camera.updateInterfaceOrientation(interface)
    }

    // MARK: - 预览区域（稳定结构）

    /// 用固定顺序的两个插槽 + 计算帧布局：
    /// 旋转/切换布局时 ZStack 结构不变，SwiftUI 不会拆除重建预览容器，
    /// 避免共享预览层被摘除导致黑屏（原 HStack/VStack 分支切换会重建）。
    /// B 路定位用 **frame + alignment 布局引擎**（而非 .offset 手动位移）：
    /// 手动 offset 在旋转完成后的几何重算中会把 B 推出显示区域
    /// （真机实测：分屏横屏旋转后 B 跑到屏幕外）。
    /// 画中画小窗使用归一化构图：轻点交换、单指拖动位置、双指缩放尺寸；
    /// 构图限制在画布内，合成录制期间也能调整。
    @ViewBuilder
    private func previewArea(controls: CaptureControlLayout) -> some View {
        let canvas = controls.canvas
        let isLandscape = controls.landscape
        ZStack {
            Color.black
            ZStack {
            // 画中画只交换展示路由，不重配物理相机输入，避免切换时黑闪。
            let primarySlot = camera.pipFraming.primarySlot
            let pipSlot: CameraSlot = primarySlot == .a ? .b : .a

            // 主路：画中画占满全屏；分屏仍固定 A 在左/上半。
            // 分屏必须显式对齐（竖屏 top / 横屏 leading）：ZStack 默认居中，
            // 不对齐时 A 会浮在垂直/水平中间，与 B 重叠（用户实测"上面的画面
            // 被下面的遮挡一部分 + 屏幕最顶上黑色"正是 A 未对齐所致）。
            previewSlot(camera.layout == .pictureInPicture ? primarySlot : .a)
                .frame(width: slotAWidth(canvas.size, isLandscape),
                       height: slotAHeight(canvas.size, isLandscape))
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: camera.layout == .pictureInPicture
                           ? .center
                           : (isLandscape ? .leading : .top))
            if camera.layout == .pictureInPicture {
                // 画中画：副路悬浮，可轻点交换主副路、拖动调整位置。
                // 手势必须挂在**外层可交互容器**上：PreviewLayerView 的底层
                // UIView（PreviewContainerView）设了 isUserInteractionEnabled=false
                // （为修"按键点不动"），UIKit hit-test 直接跳过该区域，SwiftUI
                // 的 DragGesture 若挂在预览层上永远收不到触摸（真机实测：手势
                // 代码已加但拖不动）。因此：预览层 .allowsHitTesting(false)
                // 纯显示，手势挂在外层 ZStack，.contentShape 显式声明命中区域。
                let framing = camera.pipFraming.clamped(in: canvas.size)
                let rect = framing.composition.rect(in: canvas.size)
                let appearance = framing.composition.appearance
                let cornerRadius = framing.composition.cornerRadius(for: rect.size)
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .circular)
                ZStack {
                    previewSlot(pipSlot, metering: false)
                        .opacity(appearance.opacity)
                        .allowsHitTesting(false)
                    PiPInteractionSurface(
                        enabled: camera.canEditPiP && !presentingPanel && !simulated,
                        canvas: canvas.size,
                        framing: framing,
                        input: ui.meteringInput,
                        onTap: { swapPiPSlots(in: controls) },
                        onChange: { camera.setPiPFraming($0, in: canvas.size) },
                        onCommit: { framing in
                            // 旋转、切换布局或新手势后，过期的结束回调不能覆盖新位置。
                            guard camera.pipFraming == framing else { return }
                            settlePiP(in: ui.controls ?? controls, persist: true)
                        })
                }
                .frame(width: rect.width, height: rect.height)
                .clipShape(shape)
                .overlay {
                    if appearance.border != .none {
                        shape.strokeBorder(appearance.tint.color,
                                           lineWidth: appearance.border.width(in: rect.size))
                            .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(0.25), radius: 9, x: 0, y: 3)
                .contentShape(shape)
                .position(x: rect.midX, y: rect.midY)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(camera.lensLabel(for: pipSlot))
                .accessibilityHint(camera.canEditPiP
                    ? "轻点交换主副画面，拖动移动小窗，双指缩放"
                    : "录制启动或收尾期间暂不可调整")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { swapPiPSlots(in: controls) }
                .accessibilityAction(named: "交换主副画面") {
                    swapPiPSlots(in: controls)
                }
                .disabled(!camera.canEditPiP)
            } else {
                // 分屏：B 占右/下半
                previewSlot(.b)
                    .frame(width: isLandscape ? canvas.size.width / 2 : canvas.size.width,
                           height: isLandscape ? canvas.size.height : canvas.size.height / 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: isLandscape ? .trailing : .bottom)
            }
            }
            .frame(width: canvas.size.width, height: canvas.size.height)
            .position(x: canvas.midX, y: canvas.midY)
        }
        // 尺寸变化（= 界面旋转）时：同步相机方向 + 把小窗偏移 clamp 回屏内。
        // 方向同步不能只靠 UIDevice.orientationDidChangeNotification：真机上
        // "从倾斜回正"（不经过 faceUp）时该通知不触发，画面角度停在旧值
        // （用户实测：向左倾 → 画面顺时针差 90°；向右倾 → 逆时针差 90°；
        //  放平才恢复正常）。geo.size 变化必然伴随界面旋转，此处兜底。
        .onChange(of: canvas.size) { _, _ in
            syncOrientation()
        }
    }

    /// 安全位置写回同一个构图，合成录制沿用已有时间线，绝不单独偏移预览。
    private func settlePiP(in controls: CaptureControlLayout, persist: Bool = false) {
        guard camera.canEditPiP else { return }
        camera.setPiPFraming(controls.settled(camera.pipFraming), in: controls.canvas.size,
                             persist: persist && !simulated)
    }

    private func swapPiPSlots(in controls: CaptureControlLayout) {
        guard camera.canEditPiP else { return }
        var framing = camera.pipFraming
        framing.primarySlot = framing.primarySlot == .a ? .b : .a
        camera.setPiPFraming(controls.settled(framing), in: controls.canvas.size, persist: !simulated)
    }

    /// 单路预览：纯显示容器（不拦截触摸、无镜头角标）
    /// 预览层由 CameraManager 在 init 中一次性创建并持有（永不重建，
    /// 见 CameraManager.applyConfiguration 注释），本视图只负责把它
    /// 放进视图层级、跟随布局尺寸；PreviewContainerView.didSet/
    /// layoutSubviews 负责挂载与跟随 frame。
    @ViewBuilder
    private func previewSlot(_ slot: CameraSlot, metering: Bool = true) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if let testScene {
            if camera.captureAccessReady { testScene(slot) } else { Color.black }
        } else {
            liveSlot(slot, metering: metering)
        }
        #else
        liveSlot(slot, metering: metering)
        #endif
    }

    private func liveSlot(_ slot: CameraSlot, metering: Bool) -> some View {
        PreviewLayerView(layer: slot == .a ? camera.previewLayerA : camera.previewLayerB,
                         onMount: syncOrientation)
            .overlay {
                if metering {
                    PreviewMeteringSurface(camera: camera, slot: slot, input: ui.meteringInput,
                        enabled: camera.canAdjustLensControls && scenePhase == .active && !ui.showingFunction &&
                            !ui.showingSettings && !ui.showingPendingRecordings,
                        generation: camera.previewGeneration, orientation: camera.interfaceOrientation,
                        countingDown: ui.countdown.active, recording: camera.isRecording, layout: camera.layout)
                }
            }
    }

    // MARK: 预览几何（分屏：A 占一半、B 占另一半；画中画：A 全屏、B 右下角）

    private func slotAWidth(_ canvas: CGSize, _ landscape: Bool) -> CGFloat {
        camera.layout == .pictureInPicture ? canvas.width
            : (landscape ? canvas.width / 2 : canvas.width)
    }

    private func slotAHeight(_ canvas: CGSize, _ landscape: Bool) -> CGFloat {
        camera.layout == .pictureInPicture ? canvas.height
            : (landscape ? canvas.height : canvas.height / 2)
    }

    // MARK: - 三键控制层

    private func controlOverlay(_ controls: CaptureControlLayout) -> some View {
        ZStack {
            sideButton(settings: false).position(controls.function)
            shutter.position(controls.shutter)
            sideButton(settings: true).position(controls.settings)
        }
    }

    private func sideButton(settings: Bool) -> some View {
        let hidden = compact || ui.countdown.active
        return GlassIconButton(systemImage: settings ? "gearshape.fill" : "rectangle.split.2x1") {
            ui.meteringInput.cancel()
            withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) {
                ui.showingFunction = !settings && !ui.showingFunction
                ui.showingSettings = settings && !ui.showingSettings
            }
        }
        .accessibilityLabel(settings ? "设置" : "功能")
        .accessibilityAddTraits((settings ? ui.showingSettings : ui.showingFunction) ? .isSelected : [])
        .opacity(hidden ? 0 : 1)
        .allowsHitTesting(!hidden)
        .accessibilityHidden(hidden)
    }

    private var shutter: some View {
        let pending = ui.countdown.requestID
        let recording = camera.isRecording
        return ShutterButton(input: ui.meteringInput, history: ui.shutterContacts,
                             isRecording: recording, isFinalizing: camera.isFinalizing,
                             isStarting: camera.isStarting, canStart: camera.captureAccessReady,
                             delay: ui.assists.delay, countingDown: pending != nil) {
            // 手指落在“取消”时，即使松开瞬间倒计时已结束也不能误触停录。
            guard pending == ui.countdown.requestID, recording == camera.isRecording else { return }
            if pending != nil {
                ui.countdown.cancel()
            } else if recording {
                dismissAllPanels()
                camera.stopRecording()
            } else if presentingPanel {
                dismissAllPanels()
            } else if !camera.orientationLocked && camera.captureAccessReady {
                if ui.assists.delay == .off {
                    startTake()
                } else if readyForCountdown {
                    ui.countdown.begin(ui.assists.delay, now: ProcessInfo.processInfo.systemUptime,
                                       generation: camera.previewGeneration)
                } else if camera.error == nil {
                    camera.error = .recordingFailed("当前无法开始倒计时，请确认镜头与设备状态后重试")
                }
            }
        }
        .id(pending)
    }

    private var readyForCountdown: Bool {
        UIApplication.shared.applicationState == .active &&
        !ui.showingPendingRecordings && !ui.showingSettings && !ui.showingFunction &&
        camera.error == nil && camera.captureAccessReady && !camera.orientationLocked && !camera.reframeCapture.suspended &&
        camera.isMultiCamSupported && camera.cameraA != nil && camera.cameraB != nil &&
        camera.isSessionRunning && !camera.session.isInterrupted && !camera.systemMonitor.startBlocked
    }

    private func runCountdown(_ id: UUID) async {
        while !Task.isCancelled && ui.countdown.requestID == id {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled, ui.countdown.requestID == id else { return }
            var state = ui.countdown
            let start = state.shouldStart(id: id, now: ProcessInfo.processInfo.systemUptime,
                                          generation: camera.previewGeneration, ready: readyForCountdown)
            if state.remaining != ui.countdown.remaining { ui.countdown = state }
            if start {
                startTake()
                return
            }
        }
    }

    private func startTake() {
        guard camera.captureAccessReady, !camera.orientationLocked, !ui.showingPendingRecordings, !camera.reframeCapture.suspended,
              UIApplication.shared.applicationState == .active else { return }
        syncOrientation()
        if let controls = ui.controls { settlePiP(in: controls) }
        // 到点后仍由统一入口核验实际会话、HDR 格式、温度和可用空间。
        camera.startRecording()
    }

    /// 录制中的红色计时（原生相机风格：红底圆角矩形 + 白色数字）
    /// 修复两个问题：
    ///  1. 之前玻璃胶囊在黑背景上渲染成半透明看不清 → 改红底不透明；
    ///  2. 顶部 .padding(14) 会被灵动岛/刘海遮住 → 用真实窗口安全区偏移。
    ///     注意不能读 GeometryReader 的 safeAreaInsets：CameraView 外层
    ///     ignoresSafeArea 后该值恒为 0，必须从 UIWindow 取。
    @ViewBuilder
    private func recordingTimerView() -> some View {
        if camera.isRecording {
            Button {
                ui.meteringInput.cancel()
                dismissAllPanels()
                ui.compactOverride = !compact
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(.white).frame(width: 7, height: 7)
                    Text(timeString(camera.recordingElapsed))
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                    Image(systemName: compact ? "eye" : "eye.slash").font(.caption)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("已录制 \(timeString(camera.recordingElapsed))")
            .accessibilityHint(compact ? "显示拍摄控件" : "隐藏非必要控件")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, max(windowInsets.top, 6))
            .zIndex(11)
        }
    }

    /// 录制中只显示数量，避免打开分享或恢复弹窗后遮挡快门。
    @ViewBuilder
    private func pendingRecordingsButton() -> some View {
        let locked = camera.orientationLocked || ui.countdown.active
        Group {
            if locked {
                Label("\(camera.pendingVideoURLs.count)", systemImage: "tray.and.arrow.down.fill")
                    .allowsHitTesting(false)
            } else {
                Button {
                    guard !camera.orientationLocked && !ui.countdown.active else { return }
                    ui.showingPendingRecordings = true
                } label: {
                    Label("待保存 \(camera.pendingVideoURLs.count)", systemImage: "tray.and.arrow.down.fill")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .glassCapsule()
                }
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.top, locked ? 8 : 0)
        .accessibilityLabel("有 \(camera.pendingVideoURLs.count) 段待保存视频")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, max(windowInsets.top + 6, 12))
        .padding(.leading, max(16, windowInsets.left + 8))
    }

    private var windowInsets: UIEdgeInsets {
        #if DEBUG && targetEnvironment(simulator)
        if let testInsets { return testInsets }
        #endif
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .compactMap { $0.keyWindow }
            .first?.safeAreaInsets ?? .zero
    }

    @ViewBuilder
    private func cameraStatus(controls: CaptureControlLayout, height: CGFloat) -> some View {
        let isLandscape = controls.landscape
        let left = camera.layout == .pictureInPicture && camera.pipFraming.composition.center.x > 0.5
        let inset = windowInsets
        // 横屏两侧常有取景区外的黑边，状态和警告都从画布内侧开始排版。
        let leading = max(controls.canvas.minX + 16, inset.left + 8)
        let trailing = max(controls.canvas.minX + 16, isLandscape ? max(18, inset.right) + 96 : inset.right + 8)
        let bottom = isLandscape ? max(inset.bottom, 24) : CapturePanelLayout.bottomBarInset(inset) + 90
        let centerY = controls.center(of: camera.pipFraming).y
        let liftStatus = camera.layout == .pictureInPicture &&
            centerY > height - bottom - 96 && centerY < height - bottom + 28
        MicrophoneMeterView(meter: camera.microphoneMeter, compact: compact,
                            allowSettings: !camera.orientationLocked && !ui.countdown.active, alignLeft: left)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: left ? .topLeading : .topTrailing)
            .padding(.top, max(inset.top + 48, 54))
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .zIndex(7)

        VStack(alignment: .leading, spacing: 4) {
            if let message = camera.degradationBanner {
                Text(message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 9))
            }
            if let hint = camera.recordingProgressHint { warningBadge(hint) }
            if let warning = camera.pressureHint { warningBadge(warning) }
            if !compact || camera.recordingStorage.snapshot.isLow {
                RecordingStorageView()
            }
        }
        .allowsHitTesting(false)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: liftStatus ? .topLeading : .bottomLeading)
        .padding(.leading, leading)
        .padding(.trailing, trailing)
        .padding(.top, liftStatus ? max(114, inset.top + 108) : 0)
        .padding(.bottom, liftStatus ? 0 : bottom)
        .zIndex(7)
    }

    private func warningBadge(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.yellow)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 9))
    }

    /// 首次拒绝后保留非拍摄入口，前台恢复时重新读取授权。系统限制无法在应用设置解除。
    private func permissionNotice(_ issue: String, isLandscape: Bool) -> some View {
        let inset = windowInsets
        return CapturePermissionNotice(issue: issue, restricted: camera.isPermissionRestricted)
            .padding(.top, max(12, inset.top) + (camera.pendingVideoURLs.isEmpty ? 0 : 50))
            .padding(.bottom, isLandscape ? max(inset.bottom, 12) : CapturePanelLayout.bottomBarInset(inset) + 92)
            .padding(.leading, inset.left + 16)
            .padding(.trailing, isLandscape ? CapturePanelLayout.sideBarInset(inset) + 94 : inset.right + 16)
            .zIndex(7)
    }

    /// 秒表格式化 mm:ss
    private func timeString(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
