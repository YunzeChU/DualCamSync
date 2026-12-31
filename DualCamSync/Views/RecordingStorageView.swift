import SwiftUI
import UIKit

struct RecordingStorageView: View {
    @Environment(CameraManager.self) private var camera
    var condensed = false

    private var snapshot: RecordingStorageSnapshot {
        #if DEBUG && targetEnvironment(simulator)
        if camera.isLensPreviewForTesting {
            return RecordingStorageSnapshot(hint: RecordingStorageGuard.durationHint(42 * 60),
                                            remainingSeconds: 42 * 60)
        }
        #endif
        return camera.recordingStorage.snapshot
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
            if condensed && !state.isLow {
                if let seconds = state.remainingSeconds, seconds.isFinite {
                    let minutes = Int(min(99_999, max(0, seconds / 60)))
                    Text(minutes < 1 ? "<1 分" : "\(minutes) 分")
                        .lineLimit(1).minimumScaleFactor(0.62)
                } else {
                    Text("估算中").lineLimit(1)
                }
            } else {
                Text(state.hint)
            }
        }
        .font(condensed ? .system(size: 11, weight: .medium) : .caption.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, condensed ? 4 : 10)
        .padding(.vertical, condensed ? 4 : 6)
        .background(state.isLow ? Color(red: 0.65, green: 0.07, blue: 0.08) : Color.black.opacity(0.70),
                    in: RoundedRectangle(cornerRadius: 10))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.hint)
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
