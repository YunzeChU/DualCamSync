import SwiftUI
import UIKit

struct RecordingStorageView: View {
    @Environment(CameraManager.self) private var camera

    private var snapshot: RecordingStorageSnapshot {
        #if DEBUG && targetEnvironment(simulator)
        if camera.isLensPreviewForTesting {
            return RecordingStorageSnapshot(hint: RecordingStorageGuard.durationHint(42 * 60))
        }
        #endif
        return camera.recordingStorage.snapshot
    }

    private var output: String {
        "\(camera.mode.displayName) · \(camera.preset.displayName) \(camera.preset.fps)" +
            (camera.dolbyVisionEnabled ? " · HDR" : "")
    }

    private func refresh() {
        #if DEBUG && targetEnvironment(simulator)
        if camera.isLensPreviewForTesting { return }
        #endif
        camera.refreshRecordingStorageEstimate()
    }

    var body: some View {
        let state = snapshot
        Group {
            if camera.orientationLocked {
                Text(state.hint)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(output).bold()
                        Divider().frame(height: 13).overlay(.white.opacity(0.5))
                        Text(state.hint)
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(output).bold()
                        Text(state.hint)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(state.isLow ? Color(red: 0.65, green: 0.07, blue: 0.08) : Color.black.opacity(0.70),
                    in: RoundedRectangle(cornerRadius: 10))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .task { refresh() }
        .onChange(of: camera.preset) { _, _ in refresh() }
        .onChange(of: camera.mode) { _, _ in refresh() }
        .onChange(of: camera.dolbyVisionEnabled) { _, _ in refresh() }
        .onChange(of: camera.previewGeneration) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }
}
