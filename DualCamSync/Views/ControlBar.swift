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

/// 录制快门按钮（仿原生相机：白圈 + 白色圆钮，录制中变为红色圆角方块）
struct ShutterButton: View {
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
    private var enabled: Bool { !preparing && !isFinalizing && (canStart || countingDown || isRecording) }

    var body: some View {
        ZStack {
            ZStack {
                Circle().fill(.black.opacity(0.42))
                    .frame(width: CaptureControlLayout.shutterRingSize, height: CaptureControlLayout.shutterRingSize)
                Circle()
                    .stroke(.white, lineWidth: CaptureControlLayout.shutterStroke)
                    .frame(width: CaptureControlLayout.shutterRingSize, height: CaptureControlLayout.shutterRingSize)
                if isFinalizing || preparing {
                    VStack(spacing: 2) {
                        ProgressView().tint(.white).controlSize(.small)
                        Text(preparing ? "准备中" : "收尾中")
                            .font(.caption2.weight(.medium)).foregroundStyle(.white)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                } else {
                    RoundedRectangle(cornerRadius: isRecording ? 6 : 24, style: .continuous)
                        .fill(isRecording ? Color.red : Color.white)
                        .frame(width: isRecording ? 26 : 54,
                               height: isRecording ? 26 : 54)
                        .animation(.spring(duration: 0.3), value: isRecording)
                    if countingDown {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.black)
                    } else if !isRecording, delay != .off {
                        HStack(spacing: 2) {
                            Image(systemName: "timer")
                            Text("\(delay.rawValue)")
                        }
                        .font(.subheadline.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .foregroundStyle(.black)
                    }
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .opacity(canStart || countingDown || isRecording || isFinalizing || isStarting ? 1 : 0.44)
            ShutterTouchButton(input: input, history: history, enabled: enabled, label: label, action: action)
                .frame(width: CaptureControlLayout.shutterDiameter, height: CaptureControlLayout.shutterDiameter)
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

/// 快门只接收圆内的单指操作。使用 UIKit 读取跨视图的触摸总数，避免 SwiftUI
/// 把拖动、测光或缩放时落到快门上的另一指当成独立点击。
private struct ShutterTouchButton: UIViewRepresentable {
    let input: MeteringInput
    let history: ShutterContactHistory
    let enabled: Bool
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
        if !enabled || button.input !== input { button.resetPress() }
        if button.sequence.history !== history {
            button.resetPress()
            button.sequence = ShutterTouchSequence(history: history)
        }
        button.input = input
        button.isEnabled = enabled
        button.accessibilityLabel = label
        button.action = action
    }

    static func dismantleUIView(_ button: Surface, coordinator: ()) {
        button.resetPress()
        button.action = nil
    }

    final class Surface: UIButton {
        weak var input: MeteringInput?
        var action: (() -> Void)?
        private var pressedAction: (() -> Void)?
        var sequence = ShutterTouchSequence()

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            hypot(point.x - bounds.midX, point.y - bounds.midY) <= min(bounds.width, bounds.height) / 2
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard isEnabled, let input else { return }
            let accepted = sequence.begin(input, touchCount: event?.allTouches?.count ?? 0)
            // 捕获按下时的动作。按住取消倒计时时，不能在倒计时归零后把松手改成停录。
            pressedAction = accepted ? action : nil
            layer.cornerRadius = min(bounds.width, bounds.height) / 2
            backgroundColor = accepted ? UIColor.black.withAlphaComponent(0.18) : .clear
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if event?.allTouches?.count != 1 { resetPress() }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let input else { resetPress(); return }
            let inside = touches.first.map { point(inside: $0.location(in: self), with: event) } ?? false
            let accepted = sequence.finish(input, touchCount: event?.allTouches?.count ?? 0, inside: inside)
            let callback = pressedAction
            resetPress()
            if accepted && isEnabled { callback?() }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { resetPress() }

        func resetPress() {
            if let input { sequence.cancel(input) }
            pressedAction = nil
            backgroundColor = .clear
        }

        // VoiceOver、键盘、切换控制直接触发当前可用的快门动作。
        @objc func triggerPrimary(_ sender: UIButton, event: UIEvent?) {
            guard isEnabled, event?.type != .touches else { return }
            resetPress()
            action?()
        }

        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }
            triggerPrimary(self, event: nil)
            return true
        }
    }
}
