import SwiftUI

extension PiPAppearance.Tint {
    var color: Color {
        let components = rgb
        return Color(.sRGB, red: Double(components.r), green: Double(components.g), blue: Double(components.b))
    }
}

struct PiPAppearanceOptions: View {
    let controls: CaptureControlLayout
    let onReset: () -> Void
    @Environment(CameraManager.self) private var camera
    private var style: PiPAppearance { camera.pipFraming.composition.appearance }

    private func binding<Value>(_ path: WritableKeyPath<PiPAppearance, Value>) -> Binding<Value> {
        Binding(get: { style[keyPath: path] }, set: { value in
            var framing = camera.pipFraming
            framing.composition.appearance[keyPath: path] = value
            camera.setPiPFraming(controls.settled(framing), in: controls.canvas.size, persist: true)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("小窗形状")
            CaptureChoices(values: PiPAppearance.Form.allCases, selected: style.form, label: { $0.title }) {
                binding(\.form).wrappedValue = $0
            }
            Text("边框粗细")
            CaptureChoices(values: PiPAppearance.Border.allCases, selected: style.border, label: { $0.title }) {
                binding(\.border).wrappedValue = $0
            }
            if style.border != .none {
                Text("边框颜色")
                CaptureChoices(values: PiPAppearance.Tint.allCases, selected: style.tint, label: { $0.title }) {
                    binding(\.tint).wrappedValue = $0
                }
            }
            HStack {
                Text("画面不透明度")
                Spacer()
                Text(style.opacity, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            }
            Slider(value: binding(\.opacity), in: 0.2...1, step: 0.05)
                .accessibilityLabel("小窗画面不透明度")
            Toggle("拖动松手后吸附边缘", isOn: binding(\.snapToEdges))
            Text("轻点交换，单指拖动，双指缩放。"
                + (camera.mode == .composite ? "调整会同步到合成视频。" : "只改变预览，原片分别保存。"))
                .font(.caption)
                .foregroundStyle(.white.opacity(0.84))
            Button(action: onReset) {
                Label("恢复默认画中画", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.white)
        .padding(12)
        .disabled(!camera.canEditPiP)
    }
}
