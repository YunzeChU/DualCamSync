import AVFoundation
import SwiftUI
import UIKit

/// CameraView 的 UI 状态容器。
/// 修复：iOS 26.6.1 真机上，普通 @State 变化（ui.showingFunction / ui.pipOffset）
/// 在初始态**不触发子树重算**（实测：点功能键 FUN 保持 0、面板不展开；
/// 拖动小窗 ui.pipOffset 已写入但画面不动；第一次点录制键触发 isRecording
/// 刷新后一切"一次性补上"）。而 @State 包装的 @Observable 属性变化
/// **可靠触发刷新**（camera.isRecording 从始至终正常）。因此 UI 状态
/// 全部迁入 @Observable，走已验证可靠的刷新通道。
@Observable
final class CameraUIState {
    var showingFunction = false
    var showingSettings = false
    var showingPendingRecordings = false
    var pipOffset = CGSize.zero
    var pipDragOffset = CGSize.zero
    /// 本次手势曾越过拖动阈值；即使拖回起点也绝不能被当成轻点交换。
    var pipDragExceededTapThreshold = false
    /// 只改变展示/成片构图的主副顺序；绝不交换 AVCapture 的物理 A/B 输入。
    var pipShowsA = false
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
    @State private var camera = CameraManager()
    @Environment(\.scenePhase) private var scenePhase

    /// UI 状态（@Observable 通道：iOS 26.6.1 真机普通 @State 不触发刷新，
    /// 见 CameraUIState 注释；面板开关与小窗位置必须走可靠通道）
    @State private var ui = CameraUIState()

    var body: some View {
        @Bindable var camera = camera
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()

                // 底层：双摄预览（稳定结构，旋转不重建容器）
                previewArea(geo: geo, isLandscape: isLandscape)

                // 上层：三键控制层（竖屏底部横排 / 横屏右侧竖排）
                controlOverlay(geo: geo, isLandscape: isLandscape)

                // 录制中红色计时（顶部居中）
                recordingTimerView()

                if !camera.pendingVideoURLs.isEmpty {
                    pendingRecordingsButton()
                        .zIndex(8)
                }

                // 功能面板（液态玻璃二级菜单，从功能键所在侧弹出）
                if ui.showingFunction {
                    overlayDim()
                        .onTapGesture { dismissAllPanels() }
                        .zIndex(9)
                    FunctionPanel { dismissAllPanels() }
                        .padding(isLandscape ? .trailing : .bottom,
                                 isLandscape ? 30 : 120)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: isLandscape ? .trailing : .bottom)
                        // 不用 .transition：真机上首次弹出时转场动画可能不触发，
                        // 面板停在"屏幕外/透明"的初始态 = "按键打不开"；
                        // 去掉转场后 if 条件为真即直接可见（点一次录制键触发
                        // 刷新后"能打开"，正是转场初始态被刷新的表现）。
                        // zIndex 保证压在预览层之上。
                        .zIndex(10)
                }

                // 设置面板（液态玻璃弹层，从设置键所在侧弹出）
                if ui.showingSettings {
                    overlayDim()
                        .onTapGesture { dismissAllPanels() }
                        .zIndex(9)
                    SettingsPanel { dismissAllPanels() }
                        .padding(isLandscape ? .trailing : .bottom,
                                 isLandscape ? 30 : 120)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: isLandscape ? .trailing : .bottom)
                        .zIndex(10)
                }

    /// 降级/提示横幅
                if let banner = camera.degradationBanner {
                    degradationBannerView(banner)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.38, dampingFraction: 0.85), value: ui.showingFunction)
            .animation(.spring(response: 0.38, dampingFraction: 0.85), value: ui.showingSettings)
            .animation(.snappy, value: camera.degradationBanner)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        // 录制中锁界面方向（开始方向），停止后恢复全部方向
        .background(OrientationLockView(
            lockedOrientation: camera.isRecording ? camera.interfaceOrientation : nil))
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            camera.start()
            syncOrientation()
        }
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
        .onChange(of: camera.isRecording) { _, isRecording in
            if !isRecording { syncOrientation() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // 退后台立即停止录制并保存（需求 7）
            if newPhase != .active {
                camera.stopRecording()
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
        .environment(camera)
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
    /// 画中画小窗：尺寸参考苹果原生相机（宽约屏宽 26%、高按画面比例），
    /// 可拖动（@State ui.pipOffset 记忆位置，越界 clamp 回屏内）。
    @ViewBuilder
    private func previewArea(geo: GeometryProxy, isLandscape: Bool) -> some View {
        ZStack {
            // 画中画只交换展示路由，不重配物理相机输入，避免切换时黑闪。
            let primarySlot: CameraSlot = ui.pipShowsA ? .b : .a
            let pipSlot: CameraSlot = ui.pipShowsA ? .a : .b

            // 主路：画中画占满全屏；分屏仍固定 A 在左/上半。
            // 分屏必须显式对齐（竖屏 top / 横屏 leading）：ZStack 默认居中，
            // 不对齐时 A 会浮在垂直/水平中间，与 B 重叠（用户实测"上面的画面
            // 被下面的遮挡一部分 + 屏幕最顶上黑色"正是 A 未对齐所致）。
            previewSlot(camera.layout == .pictureInPicture ? primarySlot : .a)
                .frame(width: slotAWidth(geo, isLandscape),
                       height: slotAHeight(geo, isLandscape))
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
                let pipSize = pipWindowSize(geo, isLandscape)
                ZStack {
                    previewSlot(pipSlot)
                        .allowsHitTesting(false)
                }
                .frame(width: pipSize.width, height: pipSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 9, x: 0, y: 3)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .offset(x: ui.pipOffset.width + ui.pipDragOffset.width,
                        y: ui.pipOffset.height + ui.pipDragOffset.height)
                .padding(20)
                .gesture(
                    // 录制中禁用拖动：成片小窗位置 = 录制开始位置（拍后固定）
                    canInteractWithPiP ?
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            ui.pipDragOffset = value.translation
                            if !ui.pipDragExceededTapThreshold,
                               !isPiPTap(value.translation) {
                                ui.pipDragExceededTapThreshold = true
                            }
                        }
                        .onEnded { value in
                            let shouldSwap = !ui.pipDragExceededTapThreshold
                            ui.pipDragOffset = .zero
                            ui.pipDragExceededTapThreshold = false
                            if shouldSwap {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    ui.pipShowsA.toggle()
                                }
                            } else {
                                ui.pipOffset = CGSize(
                                    width: ui.pipOffset.width + value.translation.width,
                                    height: ui.pipOffset.height + value.translation.height)
                                clampPipOffset(to: geo.size, window: pipSize, isLandscape: isLandscape)
                            }
                        } : nil
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("副画面：\(pipSlot.displayName) 路")
                .accessibilityHint(canInteractWithPiP
                    ? "轻点交换主副画面；拖动可移动小窗"
                    : "录制或保存期间不可交换或移动小窗")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: "交换主副画面") {
                    guard canInteractWithPiP else { return }
                    withAnimation(.easeInOut(duration: 0.22)) {
                        ui.pipShowsA.toggle()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topLeading)
                // 默认位置在左上角（用户要求）：竖屏顶 60/左 16、
                // 横屏顶 24/左 24，均不挡三键控件区，也不与顶部居中的
                // 红色计时重叠；打开即见，与成片位置一致
                .padding(.top, isLandscape ? 24 : 60)
                .padding(.leading, isLandscape ? 24 : 16)
            } else {
                // 分屏：B 占右/下半
                previewSlot(.b)
                    .frame(width: isLandscape ? geo.size.width / 2 : geo.size.width,
                           height: isLandscape ? geo.size.height : geo.size.height / 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: isLandscape ? .trailing : .bottom)
            }
        }
        // 尺寸变化（= 界面旋转）时：同步相机方向 + 把小窗偏移 clamp 回屏内。
        // 方向同步不能只靠 UIDevice.orientationDidChangeNotification：真机上
        // "从倾斜回正"（不经过 faceUp）时该通知不触发，画面角度停在旧值
        // （用户实测：向左倾 → 画面顺时针差 90°；向右倾 → 逆时针差 90°；
        //  放平才恢复正常）。geo.size 变化必然伴随界面旋转，此处兜底。
        .onChange(of: geo.size) { _, _ in
            syncOrientation()
            if camera.layout == .pictureInPicture {
                // 旋转后先清零拖动残留，再按新屏幕尺寸重新 clamp，
                // 保证小窗必然回到屏内（用户实测：首次竖→横旋转时小窗会
                // 跑到屏幕外，正是残留/旧基准未重算的表现）
                ui.pipDragOffset = .zero
                clampPipOffset(to: geo.size, window: pipWindowSize(geo, isLandscape),
                               isLandscape: isLandscape)
            }
        }
    }

    /// 画中画小窗尺寸：宽约屏宽 26%（参考苹果原生相机小窗），
    /// 高按当前画面比例（竖屏 9:16、横屏 16:9）——比例与合成输出一致，
    /// 保证"模式A合成时小窗大小与预览框一致、上下裁切"。
    private func pipWindowSize(_ geo: GeometryProxy, _ landscape: Bool) -> CGSize {
        let w = geo.size.width * 0.26
        let h = w * (landscape ? 9.0 / 16.0 : 16.0 / 9.0)
        return CGSize(width: w, height: h)
    }

    /// 画中画小窗内边距（与渲染处 .padding(20) 一一对应）。
    /// 渲染链：.padding(20) 在 topLeading 对齐的 frame 内会把小窗内容再内推
    /// 20pt，位置/clamp 计算必须纳入，否则"预览位置 = 成片位置"会整体偏移
    /// 约 20pt（外部审查 P7：基准不统一导致小窗相对成片向左上偏）。
    private let pipInnerInset: CGFloat = 20

    /// 计算小窗当前的归一化中心位置（0~1，y 从顶部算，与 SwiftUI 一致）。
    /// 基准 = 左上角默认位置（与 previewArea 的 padding、clampPipOffset 同一套
    /// 常量），叠加拖动偏移；录制开始前由 controlOverlay 写入
    /// camera.pipPosition，模式A合成时 makePiP 按此摆放成片小窗。
    private func currentPipNormalizedPosition(geo: GeometryProxy, isLandscape: Bool) -> CGPoint {
        let size = geo.size
        let window = pipWindowSize(geo, isLandscape)
        let baseX: CGFloat = (isLandscape ? 24 : 16) + pipInnerInset
        let baseY: CGFloat = (isLandscape ? 24 : 60) + pipInnerInset
        // 归并 pipOffset + 未松手的 pipDragOffset：手指按住没松就点录制时，
        // 写入的位置也是小窗实际渲染位置（预览 = 成片）
        let centerX = baseX + ui.pipOffset.width + ui.pipDragOffset.width + window.width / 2
        let centerY = baseY + ui.pipOffset.height + ui.pipDragOffset.height + window.height / 2
        return CGPoint(x: centerX / size.width, y: centerY / size.height)
    }

    /// 把小窗偏移限制在屏内（完整可见，四周留 8pt 边距）
    /// 基准与 PIP 小窗默认位置一致（左上角：竖屏顶 60/左 16、横屏顶 24/左 24，
    /// 各再加 pipInnerInset 内推），保证拖放手感连续、旋转后 clamp 回到左上角
    /// 默认区域。
    private func clampPipOffset(to size: CGSize, window: CGSize, isLandscape: Bool) {
        // 无偏移时小窗位于左上角默认位置（距顶/距左见 previewArea 的 padding）
        let baseX: CGFloat = (isLandscape ? 24 : 16) + pipInnerInset
        let baseY: CGFloat = (isLandscape ? 24 : 60) + pipInnerInset
        let minOX = 8 - baseX
        let maxOX = (size.width - window.width - 8) - baseX
        let minOY = 8 - baseY
        let maxOY = (size.height - window.height - 8) - baseY
        ui.pipOffset.width = min(max(ui.pipOffset.width, minOX), maxOX)
        ui.pipOffset.height = min(max(ui.pipOffset.height, minOY), maxOY)
    }

    /// Tap 和拖动共用同一个最小距离为零的手势，避免两个识别器竞争导致
    /// 拖动结束后又误触发交换。12pt 以下视为轻点。
    private func isPiPTap(_ translation: CGSize) -> Bool {
        hypot(translation.width, translation.height) < 12
    }

    /// 与手势和无障碍操作共用同一个状态门槛，避免录制刚启动或收尾时
    /// 预览构图被改写，造成成片与开始时预览不一致。
    private var canInteractWithPiP: Bool {
        !camera.isRecording && !camera.isStarting && !camera.isFinalizing
    }

    /// 单路预览：纯显示容器（不拦截触摸、无镜头角标）
    /// 预览层由 CameraManager 在 init 中一次性创建并持有（永不重建，
    /// 见 CameraManager.applyConfiguration 注释），本视图只负责把它
    /// 放进视图层级、跟随布局尺寸；PreviewContainerView.didSet/
    /// layoutSubviews 负责挂载与跟随 frame。
    private func previewSlot(_ slot: CameraSlot) -> some View {
        PreviewLayerView(layer: slot == .a ? camera.previewLayerA : camera.previewLayerB)
    }

    // MARK: 预览几何（分屏：A 占一半、B 占另一半；画中画：A 全屏、B 右下角）

    private func slotAWidth(_ geo: GeometryProxy, _ landscape: Bool) -> CGFloat {
        camera.layout == .pictureInPicture ? geo.size.width
            : (landscape ? geo.size.width / 2 : geo.size.width)
    }

    private func slotAHeight(_ geo: GeometryProxy, _ landscape: Bool) -> CGFloat {
        camera.layout == .pictureInPicture ? geo.size.height
            : (landscape ? geo.size.height : geo.size.height / 2)
    }

    // MARK: - 三键控制层

    @ViewBuilder
    private func controlOverlay(geo: GeometryProxy, isLandscape: Bool) -> some View {
        if isLandscape {
            // 横屏：右侧竖排三键（功能 / 快门 / 设置）
            HStack {
                Spacer()
                VStack(spacing: 30) {
                    GlassIconButton(systemImage: "rectangle.split.2x1") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { ui.showingFunction = true }
                    }
                    // 按钮层**不禁用也不设 allowsHitTesting**：容器一旦
                    // .allowsHitTesting(false) 会连子树一起禁用，子按钮的
                    // .allowsHitTesting(true) 无法覆盖（真机实测全键失效）。
                    // 面板内部行已有 isRecording/isFinalizing 防护（录制中
                    // 改设置 setter 静默 return），保证首次启动面板必能打开。
                    Spacer()
                    ShutterButton(isRecording: camera.isRecording) {
                        if camera.isRecording {
                            camera.stopRecording()
                        } else {
                            // 录制前把当前小窗实际位置与圆角比例写入，
                            // 成片小窗 = 录制开始时的预览（位置 + 圆角一致）
                            camera.pipPosition = currentPipNormalizedPosition(geo: geo, isLandscape: isLandscape)
                            camera.pipCornerRadiusRatio = 18 / pipWindowSize(geo, isLandscape).width
                            camera.pipPrimarySlot = ui.pipShowsA ? .b : .a
                            camera.startRecording()
                        }
                    }
                    Spacer()
                    GlassIconButton(systemImage: "gearshape.fill") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { ui.showingSettings = true }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 28)
            }
            // 布局容器空区域默认不参与命中（Spacer/间隙穿透），
            // 不会拦截底层 PIP 小窗的拖动手势，无需 allowsHitTesting。
        } else {
            // 竖屏：底部横排三键（功能 / 快门 / 设置）
            VStack {
                Spacer()
                HStack(spacing: 40) {
                    GlassIconButton(systemImage: "rectangle.split.2x1") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { ui.showingFunction = true }
                    }
                    // 按钮层**不禁用也不设 allowsHitTesting**：容器一旦
                    // .allowsHitTesting(false) 会连子树一起禁用，子按钮的
                    // .allowsHitTesting(true) 无法覆盖（真机实测全键失效）。
                    // 面板内部行已有 isRecording/isFinalizing 防护（录制中
                    // 改设置 setter 静默 return），保证首次启动面板必能打开。
                    ShutterButton(isRecording: camera.isRecording) {
                        if camera.isRecording {
                            camera.stopRecording()
                        } else {
                            // 录制前把当前小窗实际位置与圆角比例写入，
                            // 成片小窗 = 录制开始时的预览（位置 + 圆角一致）
                            camera.pipPosition = currentPipNormalizedPosition(geo: geo, isLandscape: isLandscape)
                            camera.pipCornerRadiusRatio = 18 / pipWindowSize(geo, isLandscape).width
                            camera.pipPrimarySlot = ui.pipShowsA ? .b : .a
                            camera.startRecording()
                        }
                    }
                    GlassIconButton(systemImage: "gearshape.fill") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { ui.showingSettings = true }
                    }
                }
                .padding(.bottom, 46)
            }
            // 布局容器空区域默认不参与命中（Spacer/间隙穿透），
            // 不会拦截底层 PIP 小窗的拖动手势，无需 allowsHitTesting。
        }
    }

    /// 录制中的红色计时（原生相机风格：红底圆角矩形 + 白色数字）
    /// 修复两个问题：
    ///  1. 之前玻璃胶囊在黑背景上渲染成半透明看不清 → 改红底不透明；
    ///  2. 顶部 .padding(14) 会被灵动岛/刘海遮住 → 用真实窗口安全区偏移。
    ///     注意不能读 GeometryReader 的 safeAreaInsets：CameraView 外层
    ///     ignoresSafeArea 后该值恒为 0，必须从 UIWindow 取。
    private func recordingTimerView() -> some View {
        HStack(spacing: 5) {
            if camera.isRecording {
                Circle()
                    .fill(.white)
                    .frame(width: 7, height: 7)
                Text(timeString(camera.recordingElapsed))
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.red, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .opacity(camera.isRecording ? 1 : 0)
        .allowsHitTesting(false)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, max(Self.topSafeInset() + 8, 14))
    }

    /// 相册保存失败时的可见恢复入口；不遮挡录制计时，也不拦截预览手势。
    private func pendingRecordingsButton() -> some View {
        Button {
            ui.showingPendingRecordings = true
        } label: {
            Label("待保存 \(camera.pendingVideoURLs.count)", systemImage: "tray.and.arrow.down.fill")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassCapsule()
        }
        .accessibilityLabel("有 \(camera.pendingVideoURLs.count) 段待保存视频")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, max(Self.topSafeInset() + 8, 14))
        .padding(.trailing, 16)
    }

    /// 从窗口读取真实顶部安全区（灵动岛/刘海高度）
    private static func topSafeInset() -> CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .compactMap { $0.keyWindow }
            .first?.safeAreaInsets.top ?? 0
    }

    /// 降级横幅
    private func degradationBannerView(_ text: String) -> some View {
        VStack {
            Spacer().frame(height: 64)
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassCapsule()
            Spacer()
        }
        .padding(.horizontal, 30)
        .allowsHitTesting(false)  // 全屏透明容器，命中测试必须让出（否则挡 PIP 小窗拖动）
    }

    /// 面板背景遮罩
    private func overlayDim() -> some View {
        Color.black.opacity(0.35)
            .ignoresSafeArea()
            .transition(.opacity)
    }

    /// 秒表格式化 mm:ss
    private func timeString(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
