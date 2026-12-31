import SwiftUI
import UIKit

struct MicrophoneMeterView: View {
    let meter: MicrophoneMeter
    var compact = false
    var allowSettings = true
    var alignLeft = false
    var condensed = false
    @Environment(CameraManager.self) private var camera

    private var currentReading: MicrophoneMeter.Reading {
        #if DEBUG && targetEnvironment(simulator)
        if camera.isLensPreviewForTesting {
            return .init(status: .active, inputName: "内置麦克风", level: 0.62, peak: 0.76)
        }
        #endif
        return meter.reading
    }

    var body: some View {
        let reading = currentReading
        if reading.status == .permissionDenied && allowSettings && !camera.orientationLocked {
            Button {
                guard allowSettings, !camera.orientationLocked, currentReading.status == .permissionDenied else { return }
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            } label: {
                meterView(reading, openSettings: true)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(reading.status.message)，打开设置")
        } else if !compact || reading.status != .active {
            meterView(reading, openSettings: false)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reading.inputName)
                .accessibilityValue(reading.status == .active
                    ? "输入电平 \(Int(reading.level * 100))%" : reading.status.message)
        }
    }

    private func shortStatus(_ status: MicrophoneMeter.Status) -> String {
        switch status {
        case .permissionRequired: return "待授权"
        case .permissionDenied: return "未授权"
        case .noInput: return "无输入"
        case .inactive: return "未启动"
        case .interrupted: return "已中断"
        case .waiting: return "等待中"
        case .unavailable: return "不可用"
        case .active: return "电平"
        }
    }

    private func meterView(_ reading: MicrophoneMeter.Reading, openSettings: Bool) -> some View {
        VStack(alignment: condensed ? .center : .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: reading.status == .permissionDenied ? "mic.slash" : "mic")
                if !condensed {
                    Text(reading.inputName).lineLimit(1).minimumScaleFactor(0.84)
                }
            }
            .font(.caption2)
            if reading.status == .active {
                HStack(spacing: condensed ? 1 : 2) {
                    ForEach(0..<12) { index in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Float(index) / 12 < reading.level
                                  ? (index >= 10 ? Color.red : Color.green)
                                  : Color.white.opacity(0.2))
                            .frame(width: condensed ? 2 : 4, height: 6)
                    }
                }
            } else {
                Text(openSettings ? "打开设置" : shortStatus(reading.status))
                    .font(.system(size: condensed ? 10 : 12, weight: .medium))
                    .foregroundStyle(.yellow)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .foregroundStyle(.white)
        .padding(condensed ? 2 : 8)
        .frame(minWidth: condensed ? 44 : nil, minHeight: condensed ? 44 : nil)
        .background(.black.opacity(0.67), in: RoundedRectangle(cornerRadius: 9))
        .frame(maxWidth: condensed ? 44 : 180, alignment: alignLeft ? .leading : .trailing)
    }
}
