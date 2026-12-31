import SwiftUI
import UIKit

/// 玻璃按钮按压反馈：手指按下轻微缩小，松手回弹（原生手感）
struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// 玻璃圆形图标按钮（功能键 / 设置键）
/// 命中修复：glassEffect 的 UIKit 命中层（UIGlassEffectView）在拖动小窗等
/// body 重算后可能不同步，导致按钮收不到触摸（真机症状：拖动小窗后功能/
/// 设置键点不了、点非玻璃的录制键触发刷新后恢复）。因此**玻璃装饰与命中
/// 载体分离**：外层 Button 承担命中（普通 SwiftUI 命中），玻璃圆只做外观
/// 且 .allowsHitTesting(false) 不参与命中。
struct GlassIconButton: View {
    let systemImage: String
    var size: CGFloat = CaptureControlLayout.buttonDiameter
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                // 玻璃装饰：纯外观，不参与命中（UIGlassEffectView 命中缺陷的根源）
                Circle()
                    .fill(.black.opacity(0.36))
                    .glassEffect(.regular, in: .circle)
                    .clipShape(Circle())
                    .allowsHitTesting(false)
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 1, y: 1)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
        .contentShape(Circle())   // 固定命中形状，点击更灵敏
    }
}

/// 操作区与取景画布完全分开。横屏沿右边排列，两档均保留 44 pt 以上的命中高度。
struct CaptureOutputControl: View {
    let frame: CGRect
    let landscape: Bool
    let selected: RecordingMode
    let locked: Bool
    let choose: (RecordingMode) -> Void

    var body: some View {
        let axis = landscape ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        axis {
            ForEach(RecordingMode.allCases) { mode in
                let active = mode == selected
                let brief = mode == .composite ? "合成" : "分开"
                Button { choose(mode) } label: {
                    Text(landscape || frame.width < 158 ? brief : mode.displayName)
                        .font(.system(size: 14, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                        .foregroundStyle(active ? Color.yellow : .white.opacity(locked ? 0.50 : 0.86))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if active {
                                Capsule().fill(Color(white: 0.19))
                                    .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1) }
                                    .padding(.vertical, landscape ? 2 : 5)
                                    .padding(.horizontal, landscape ? 5 : 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.displayName)
                .accessibilityAddTraits(active ? .isSelected : [])
                .disabled(locked)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .background {
            Capsule().fill(Color(white: 0.105))
                .padding(.horizontal, landscape ? 3 : 0)
                .padding(.vertical, landscape ? 0 : 3)
        }
        .position(x: frame.midX, y: frame.midY)
    }
}

/// 触点按下和抬起必须属于同一个操作。nil 表示当前没有可触发的快门操作。
private enum ShutterIntent: Equatable {
    case start(ShutterDelay)
    case cancelCountdown
    case stop
}

/// 取景内的录像快门。红色圆钮在录制中收为圆角方块，玻璃环及点击区域保持不动。
struct ShutterButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let input: MeteringInput
    let history: ShutterContactHistory
    let isRecording: Bool
    let isFinalizing: Bool
    var isStarting = false
    var canStart = true
    let delay: ShutterDelay
    let countingDown: Bool
    let action: () -> Void

    // 合成写入器等待首帧时也可能已经进入录制，必须保留手动结束入口。
    private var preparing: Bool { isStarting && !isRecording }
    private var intent: ShutterIntent? {
        guard !preparing, !isFinalizing else { return nil }
        if countingDown { return .cancelCountdown }
        if isRecording { return .stop }
        return canStart ? .start(delay) : nil
    }

    var body: some View {
        ZStack {
            ZStack {
                Circle().fill(.black.opacity(isRecording ? 0.52 : 0.25))
                    .glassEffect(.regular, in: .circle)
                    .frame(width: CaptureControlLayout.shutterRingSize, height: CaptureControlLayout.shutterRingSize)
                Circle()
                    .stroke(.white.opacity(isRecording ? 0.65 : 0.92), lineWidth: CaptureControlLayout.shutterStroke)
                    .frame(width: CaptureControlLayout.shutterRingSize, height: CaptureControlLayout.shutterRingSize)
                if isFinalizing || preparing {
                    VStack(spacing: 2) {
                        ProgressView().tint(.white).controlSize(.small)
                        Text(preparing ? "准备中" : "收尾中")
                            .font(.caption2.weight(.medium)).foregroundStyle(.white)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                } else {
                    RoundedRectangle(cornerRadius: isRecording ? 8 : 32, style: .circular)
                        .fill(Color(red: 1, green: 0.22, blue: 0.20))
                        .frame(width: isRecording ? 34 : 64, height: isRecording ? 34 : 64)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isRecording)
                    if countingDown {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                    } else if !isRecording, delay != .off {
                        HStack(spacing: 2) {
                            Image(systemName: "timer")
                            Text("\(delay.rawValue)")
                        }
                        .font(.subheadline.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .foregroundStyle(.white)
                    }
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .opacity(canStart || countingDown || isRecording || isFinalizing || isStarting ? 1 : 0.44)
            ShutterTouchButton(input: input, history: history, intent: intent, label: label, action: action)
                .frame(width: CaptureControlLayout.shutterDiameter, height: CaptureControlLayout.shutterDiameter)
                .disabled(intent == nil)
        }
        .frame(width: CaptureControlLayout.shutterDiameter, height: CaptureControlLayout.shutterDiameter)
        .contentShape(Circle())
    }

    private var label: String {
        if isFinalizing { return "视频收尾中" }
        if preparing { return "正在准备录制" }
        if countingDown { return "取消倒计时" }
        if isRecording { return "停止录制" }
        return delay == .off ? "开始录制" : "\(delay.title)后开始录制"
    }
}

/// 停止录制只接受一次短距离点按。任意采样越过阈值或圆形热区，即使滑回也不能恢复。
struct ShutterTapPath {
    static let maximumTravel: CGFloat = 14
    private var origin: CGPoint?

    static func contains(_ point: CGPoint, in bounds: CGRect) -> Bool {
        guard bounds.width > 0, bounds.height > 0 else { return false }
        return hypot(point.x - bounds.midX, point.y - bounds.midY) <= min(bounds.width, bounds.height) / 2
    }

    mutating func begin(at point: CGPoint, in bounds: CGRect) -> Bool {
        origin = Self.contains(point, in: bounds) ? point : nil
        return origin != nil
    }

    mutating func move(to point: CGPoint, in bounds: CGRect) -> Bool {
        guard let origin, Self.contains(point, in: bounds),
              hypot(point.x - origin.x, point.y - origin.y) <= Self.maximumTravel else {
            cancel()
            return false
        }
        return true
    }

    mutating func finish(at point: CGPoint, in bounds: CGRect) -> Bool {
        defer { cancel() }
        return move(to: point, in: bounds)
    }

    mutating func cancel() { origin = nil }
}

/// 快门只接收圆内的单指操作。使用 UIKit 读取跨视图的触摸总数，避免 SwiftUI
/// 把拖动、测光或缩放时落到快门上的另一指当成独立点击。
private struct ShutterTouchButton: UIViewRepresentable {
    let input: MeteringInput
    let history: ShutterContactHistory
    let intent: ShutterIntent?
    let label: String
    let action: () -> Void

    func makeUIView(context: Context) -> Surface {
        let button = Surface(frame: .zero)
        button.isMultipleTouchEnabled = true
        button.isAccessibilityElement = true
        button.addTarget(button, action: #selector(Surface.triggerPrimary(_:event:)), for: .primaryActionTriggered)
        return button
    }

    func updateUIView(_ button: Surface, context: Context) {
        let available = context.environment.isEnabled ? intent : nil
        if button.input !== input || button.intent != available { button.resetPress() }
        if button.sequence.history !== history {
            button.resetPress()
            button.sequence = ShutterTouchSequence(history: history)
        }
        button.input = input
        button.intent = available
        button.action = available == nil ? nil : action
        button.isEnabled = available != nil
        button.accessibilityLabel = label
    }

    static func dismantleUIView(_ button: Surface, coordinator: ()) {
        button.resetPress()
        button.intent = nil
        button.isEnabled = false
        button.action = nil
    }

    final class Surface: UIButton {
        weak var input: MeteringInput?
        var action: (() -> Void)?
        private var pressedAction: (() -> Void)?
        private var stopTap = ShutterTapPath()
        var intent: ShutterIntent?
        var sequence = ShutterTouchSequence()
        private var recording: Bool { intent == .stop }
        private var canActivate: Bool { intent != nil && isEnabled && action != nil }

        // SwiftUI 会同步环境中的 isEnabled。即使外部重新启用 UIButton，也不能凭空产生快门操作。
        override var isEnabled: Bool {
            get { super.isEnabled && intent != nil }
            set {
                super.isEnabled = newValue && intent != nil
                if !super.isEnabled && pressedAction != nil { resetPress() }
            }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            ShutterTapPath.contains(point, in: bounds)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard canActivate, let input, let touch = touches.first,
                  sequence.begin(input, touchCount: event?.allTouches?.count ?? 0),
                  !recording || stopTap.begin(at: touch.location(in: self), in: bounds) else {
                resetPress()
                return
            }
            // 捕获按下时的动作。按住取消倒计时时，不能在倒计时归零后把松手改成停录。
            pressedAction = action
            layer.cornerRadius = min(bounds.width, bounds.height) / 2
            backgroundColor = UIColor.black.withAlphaComponent(0.18)
        }

        // 快速滑出又滑回时，UIKit 可能把多段移动合并到同一个回调。
        private func acceptsIntermediateLocations(_ touch: UITouch, event: UIEvent?) -> Bool {
            guard stopTap.move(to: touch.previousLocation(in: self), in: bounds) else { return false }
            for sample in event?.coalescedTouches(for: touch) ?? [] {
                guard stopTap.move(to: sample.location(in: self), in: bounds) else { return false }
            }
            return true
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard canActivate, event?.allTouches?.count == 1, let touch = touches.first else { resetPress(); return }
            if recording && (!acceptsIntermediateLocations(touch, event: event) ||
                             !stopTap.move(to: touch.location(in: self), in: bounds)) {
                resetPress()
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard canActivate, let input, let touch = touches.first else { resetPress(); return }
            let location = touch.location(in: self)
            let inside = recording
                ? acceptsIntermediateLocations(touch, event: event) && stopTap.finish(at: location, in: bounds)
                : point(inside: location, with: event)
            let accepted = sequence.finish(input, touchCount: event?.allTouches?.count ?? 0, inside: inside)
            let callback = pressedAction
            resetPress()
            if accepted && canActivate { callback?() }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { resetPress() }

        func resetPress() {
            if let input { sequence.cancel(input) }
            stopTap.cancel()
            pressedAction = nil
            backgroundColor = .clear
        }

        // VoiceOver、键盘、切换控制直接触发当前可用的快门动作。
        @objc func triggerPrimary(_ sender: UIButton, event: UIEvent?) {
            guard canActivate, event?.type != .touches else { return }
            resetPress()
            action?()
        }

        override func accessibilityActivate() -> Bool {
            guard canActivate else { return false }
            triggerPrimary(self, event: nil)
            return true
        }
    }
}
