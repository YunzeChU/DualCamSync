import SwiftUI
import UIKit

struct RecordingStorageView: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        Text(camera.recordingStorage.snapshot.hint)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(camera.recordingStorage.snapshot.isLow ? Color.orange : Color.white.opacity(0.85))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
            .allowsHitTesting(false)
            .accessibilityLabel("剩余录制时间估算，\(camera.recordingStorage.snapshot.hint)")
            .task { camera.refreshRecordingStorageEstimate() }
            .onChange(of: camera.preset) { _, _ in camera.refreshRecordingStorageEstimate() }
            .onChange(of: camera.mode) { _, _ in camera.refreshRecordingStorageEstimate() }
            .onChange(of: camera.dolbyVisionEnabled) { _, _ in camera.refreshRecordingStorageEstimate() }
            .onChange(of: camera.previewGeneration) { _, _ in camera.refreshRecordingStorageEstimate() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                camera.refreshRecordingStorageEstimate()
            }
    }
}
