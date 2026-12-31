#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import DualCamSync

final class SettingsPreviewTests: XCTestCase {
    @MainActor
    func testSettingsDuringRecording() async throws {
        let size = CGSize(width: 393, height: 852)
        let insets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        var swapped = PiPFraming()
        swapped.primarySlot = .b
        let controls = CaptureControlLayout(size: size, insets: insets)
        camera.setPiPFraming(controls.settled(swapped), in: controls.canvas.size)
        camera.exposureBias[CameraSlot.b.index] = -0.7
        camera.focusLockState[CameraSlot.b.index] = true
        camera.isRecording = true
        camera.recordingElapsed = 73
        let ui = CameraUIState(assists: ShootingAssists(defaults: nil))
        ui.showingSettings = true
        let screen = CameraView(previewing: camera, ui: ui, insets: insets) { slot in
            AnyView(SyntheticLandscape(slot: slot))
        }
        try await attachDCSPreview(screen, named: "SettingsRecording", size: size)
        XCTAssertEqual(camera.visibleSlots, [.b, .a])
        XCTAssertEqual(camera.role(for: .b), "主画面")
        XCTAssertEqual(camera.lensDisplayName(for: .b), "前置相机")
        XCTAssertTrue(camera.lensLabel(for: .b).contains("（B）"))
        XCTAssertEqual(camera.exposureBias, [0.3, -0.7])
        XCTAssertTrue(camera.canAdjustLensControls)
        XCTAssertTrue(camera.orientationLocked)
        XCTAssertTrue(camera.isRecording)
        XCTAssertEqual(camera.recordingElapsed, 73)
        XCTAssertFalse(camera.isFinalizing)
        XCTAssertFalse(camera.session.isRunning)
    }

    @MainActor
    func testPendingRecordingsFromGeneratedPair() async throws {
        let files = FileManager.default
        let id = UUID().uuidString
        let folder = files.temporaryDirectory
            .appendingPathComponent("PendingPreview-\(id)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let pair = ["A", "B"].map { folder.appendingPathComponent("DCS_\(id)_\($0).mp4") }
        try await writeLandscapeFixture(pair[0], slot: .a, audio: false, frameCount: 18)
        try await writeLandscapeFixture(pair[1], slot: .b, audio: false, frameCount: 18)
        // Bypass launch migration, the recovery registry and Photos. The real
        // List reads the file dates, sizes and thumbnails from this pair only.
        let camera = CameraManager(previewOnly: true)
        XCTAssertTrue(camera.pendingVideoURLs.isEmpty)
        camera.pendingVideoURLs = pair
        let before = try pair.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        try await attachDCSPreview(PendingRecordingsView(camera: camera),
                                   named: "PendingRecordings", size: CGSize(width: 393, height: 852))
        XCTAssertEqual(camera.pendingVideoURLs, pair)
        XCTAssertTrue(camera.hasVideosToRetry)
        XCTAssertFalse(camera.isSavingVideos)
        XCTAssertFalse(camera.session.isRunning)
        XCTAssertEqual(try pair.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }, before)
    }
}
#endif
