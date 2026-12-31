import CoreMotion
import SwiftUI
import UIKit

struct AssistOptions: View {
    @Environment(ShootingAssists.self) private var assists
    @Environment(CameraManager.self) private var camera

    var body: some View {
        @Bindable var assists = assists
        VStack(alignment: .leading, spacing: 12) {
            Text("开录倒计时").font(.subheadline.weight(.medium))
            CaptureChoices(values: ShutterDelay.allCases, selected: assists.delay,
                           label: { $0.title }, enabled: { _ in !camera.orientationLocked }) { assists.delay = $0 }
            Toggle("九宫格", isOn: $assists.grid)
            Toggle("安全区参考线", isOn: $assists.safeArea)
            Toggle("水平仪", isOn: $assists.level)
            Text("辅助线仅用于取景。虚线框与画面各边相距 10%。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.84))
            Toggle("开录时精简界面", isOn: $assists.compact)
            Text("录制中轻点上方的红色计时器，可随时隐藏或显示控件。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.84))
        }
        .font(.subheadline)
        .foregroundStyle(.white)
        .tint(.green)
        .padding(12)
    }
}

struct ShootingGuides: View {
    @Environment(ShootingAssists.self) private var assists
    let orientation: UIInterfaceOrientation
    let motionEnabled: Bool

    var body: some View {
        ZStack {
            if assists.grid {
                ThirdsGrid().stroke(.white.opacity(0.55), lineWidth: 0.75)
                    .shadow(color: .black.opacity(0.55), radius: 1)
            }
            if assists.safeArea {
                GeometryReader { geo in
                    Rectangle()
                        .stroke(.white.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .padding(.horizontal, geo.size.width * 0.1)
                        .padding(.vertical, geo.size.height * 0.1)
                        .shadow(color: .black.opacity(0.55), radius: 1)
                }
            }
            if assists.level && motionEnabled {
                HorizonGauge(orientation: orientation)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct ThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction: CGFloat in [1 / 3.0, 2 / 3.0] {
            let x = rect.minX + rect.width * fraction
            let y = rect.minY + rect.height * fraction
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

/// 独立观察重力，仅让水平仪重绘。传感器回调不接触录制会话、预览层或合成器。
@Observable
private final class PreviewLevelSensor {
    @ObservationIgnored private var source: CMMotionManager?
    private(set) var gravity: CMAcceleration?
    private(set) var unavailable = false

    func start() {
        guard source == nil else { return }
        let manager = CMMotionManager()
        guard manager.isDeviceMotionAvailable else { unavailable = true; return }
        source = manager
        unavailable = false
        manager.deviceMotionUpdateInterval = 0.1
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self, weak manager] motion, error in
            guard let self, let manager, self.source === manager else { return }
            if let motion {
                self.gravity = motion.gravity
            } else if error != nil {
                self.stop()
                self.unavailable = true
            }
        }
    }

    func stop() {
        source?.stopDeviceMotionUpdates()
        source = nil
        gravity = nil
    }

    deinit { source?.stopDeviceMotionUpdates() }
}

private struct HorizonGauge: View {
    let orientation: UIInterfaceOrientation
    @State private var sensor = PreviewLevelSensor()

    var body: some View {
        ZStack {
            if sensor.unavailable {
                Text("水平仪不可用").font(.caption).foregroundStyle(.white)
            } else if let g = sensor.gravity,
                      let reading = LevelReading.project(x: g.x, y: g.y, orientation: orientation) {
                let tint: Color = reading.aligned ? .yellow : .white
                switch reading {
                case .horizon(let angle):
                    HStack(spacing: 70) {
                        Capsule().frame(width: 18, height: 2)
                        Capsule().frame(width: 18, height: 2)
                    }
                    .foregroundStyle(tint)
                    Capsule().fill(tint).frame(width: 66, height: 2)
                        .rotationEffect(.degrees(reading.aligned ? 0 : angle))
                case .overhead(let x, let y):
                    Circle().stroke(tint, lineWidth: 1.5).frame(width: 17, height: 17)
                    Circle().fill(tint).frame(width: 7, height: 7)
                        .offset(x: x * 130, y: y * 130)
                }
            }
        }
        .frame(width: 114, height: 70)
        .shadow(color: .black.opacity(0.8), radius: 1.5)
        .onAppear { sensor.start() }
        .onDisappear { sensor.stop() }
    }
}

struct CountdownDisplay: View {
    let remaining: Int
    var body: some View {
        VStack(spacing: 6) {
            Text("\(remaining)")
                .font(.system(size: 70, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .shadow(color: .black.opacity(0.75), radius: 5)
            Text("轻点快门取消")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule())
        }
        .foregroundStyle(.white)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("倒计时 \(remaining) 秒，轻点快门取消")
    }
}
