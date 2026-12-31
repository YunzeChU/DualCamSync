import SwiftUI
import UIKit

struct MicrophoneMeterView: View {
    let meter: MicrophoneMeter
    var compact = false
    var allowSettings = true
    var alignLeft = false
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
        if !compact || reading.status != .active {
            meterView(reading)
                .allowsHitTesting(reading.status == .permissionDenied && allowSettings)
        }
    }

    private func meterView(_ reading: MicrophoneMeter.Reading) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: reading.status == .permissionDenied ? "mic.slash" : "mic")
                Text(reading.inputName).lineLimit(1)
            }
            .font(.caption2)
            if reading.status == .active {
                HStack(spacing: 2) {
                    ForEach(0..<12) { index in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Float(index) / 12 < reading.level
                                  ? (index >= 10 ? Color.red : Color.green)
                                  : Color.white.opacity(0.2))
                            .frame(width: 5, height: 6)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("麦克风输入电平")
                .accessibilityValue("\(Int(reading.level * 100))%")
            } else {
                Text(reading.status.message).font(.caption).foregroundStyle(.white.opacity(0.86))
            }
            if reading.status == .permissionDenied && allowSettings {
                Button("打开设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
            }
        }
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.67), in: RoundedRectangle(cornerRadius: 9))
        .frame(maxWidth: 180, alignment: alignLeft ? .leading : .trailing)
    }
}
