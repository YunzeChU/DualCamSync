import AVFoundation
import XCTest
@testable import DualCamSync

final class CaptureAccessTests: XCTestCase {
    func testInitialGrantAndDuplicateCompletionsStartExactlyOnce() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        XCTAssertFalse(state.begin(supported: true))
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .unchanged)
        XCTAssertNil(state.missing)
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .initialize)
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.phase, .ready)
        XCTAssertNil(state.missing)
    }

    func testDenialAndRestrictionsDescribeBothInputsWithoutRepeatingPrompts() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .denied, microphone: .denied, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.missing, "需要相机和麦克风权限")
        XCTAssertFalse(state.restricted)
        XCTAssertFalse(state.begin(supported: true))
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .denied, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.missing, "需要麦克风权限")
        XCTAssertEqual(state.refresh(camera: .restricted, microphone: .denied, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.missing, "相机权限受系统限制，需要麦克风权限")
        XCTAssertTrue(state.restricted)
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .restricted, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.missing, "麦克风权限受系统限制")
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .notDetermined, active: true, busy: false), .unchanged)
        XCTAssertFalse(state.restricted)
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .initialize)
        XCTAssertNil(state.missing)
    }

    func testReturningFromSettingsDefersUntilActiveAndNotCapturingOrEditing() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .denied, microphone: .authorized, active: true, busy: false), .unchanged)
        XCTAssertEqual(state.missing, "需要相机权限")
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: false, busy: false), .unchanged)
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: true), .unchanged)
        XCTAssertEqual(state.phase, .waiting)
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .initialize)
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .unchanged)
    }

    func testUnsupportedDeviceNeverRequestsAccess() {
        var state = CaptureAccess()
        XCTAssertFalse(state.begin(supported: false))
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false), .unchanged)
        XCTAssertNil(state.missing)
        XCTAssertEqual(state.phase, .unsupported)
    }

    func testRevocationWhileIdleOnlyRestoresAfterBothGrantsWithoutReinitializing() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        state.requestFinished()
        XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false),
                       .initialize)
        for (video, audio) in [(AVAuthorizationStatus.denied, AVAuthorizationStatus.authorized),
                               (.authorized, .restricted), (.restricted, .denied), (.authorized, .notDetermined)] {
            XCTAssertEqual(state.refresh(camera: video, microphone: audio, active: false, busy: false), .unchanged)
            XCTAssertEqual(state.refresh(camera: video, microphone: audio, active: true, busy: true), .unchanged)
            XCTAssertEqual(state.phase, .ready)
            XCTAssertNil(state.missing)
            XCTAssertEqual(state.refresh(camera: video, microphone: audio, active: true, busy: false), .revoked)
            XCTAssertEqual(state.phase, .waiting)
            XCTAssertNotNil(state.missing)
            XCTAssertFalse(state.begin(supported: true))
            XCTAssertEqual(state.refresh(camera: video, microphone: audio, active: true, busy: false), .unchanged)
            XCTAssertEqual(state.refresh(camera: .authorized, microphone: .denied, active: true, busy: false),
                           .unchanged)
            XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: true),
                           .unchanged)
            XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false),
                           .restore)
            XCTAssertEqual(state.refresh(camera: .authorized, microphone: .authorized, active: true, busy: false),
                           .unchanged)
            XCTAssertNil(state.missing)
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testAccessChecksCannotInterruptCaptureOrResetFramingAndRecovery() {
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        camera.setPiPFraming(PiPFraming(primarySlot: .b), in: CGSize(width: 393, height: 700))
        camera.preset = .hd30
        camera.exposureBias = [0.8, -0.5]
        let original = camera.shootingConfiguration
        let pending = URL(fileURLWithPath: "/simulation/pending.mp4")
        camera.pendingVideoURLs = [pending]
        for (starting, recording, finalizing) in [
            (true, false, false), (false, true, false), (false, false, true)
        ] {
            camera.isStarting = starting
            camera.isRecording = recording
            camera.isFinalizing = finalizing
            camera.simulateCaptureAccess(camera: .denied, microphone: .denied)
            XCTAssertTrue(camera.captureAccessReady)
            XCTAssertEqual(camera.isStarting, starting)
            XCTAssertEqual(camera.isRecording, recording)
            XCTAssertEqual(camera.isFinalizing, finalizing)
            XCTAssertEqual(camera.previewGeneration, 0)
        }
        camera.isFinalizing = false
        camera.simulateCaptureAccess(camera: .authorized, microphone: .denied)
        XCTAssertFalse(camera.captureAccessReady)
        XCTAssertEqual(camera.missingPermissionSummary, "需要麦克风权限")
        camera.startRecording()
        XCTAssertFalse(camera.isRecording)
        camera.simulateCaptureAccess(camera: .authorized, microphone: .authorized)
        XCTAssertTrue(camera.captureAccessReady)
        XCTAssertEqual(camera.shootingConfiguration, original)
        XCTAssertEqual(camera.exposureBias, [0.8, -0.5])
        XCTAssertEqual(camera.pendingVideoURLs, [pending])
        XCTAssertTrue(camera.beginReframeEditor(countingDown: false))
        camera.simulateCaptureAccess(camera: .denied, microphone: .denied)
        XCTAssertTrue(camera.captureAccessReady)
        XCTAssertEqual(camera.pendingVideoURLs, [pending])
    }

    @MainActor
    func testDeniedAccessBlocksSettingsAndRecordingButAllowsOfflineEditing() {
        let camera = CameraManager(previewOnly: true)
        camera.configureDeniedPreviewForTesting()
        camera.setMode(.composite)
        camera.setPreset(.hd60)
        camera.setDolbyVision(true)
        camera.setStabilization(false, slot: .a)
        camera.setSpatialAudio(false)
        camera.setLayout(.split)
        camera.startRecording()
        XCTAssertFalse(camera.captureAccessReady)
        XCTAssertFalse(camera.isRecording)
        XCTAssertEqual(camera.mode, .dualFiles)
        XCTAssertEqual(camera.preset, .uhd30)
        XCTAssertTrue(camera.stabilizationEnabled[0])
        XCTAssertTrue(camera.spatialAudioEnabled)
        XCTAssertFalse(camera.dolbyVisionEnabled)
        XCTAssertEqual(camera.layout, .pictureInPicture)
        XCTAssertEqual(camera.previewGeneration, 0)
        XCTAssertNil(camera.error)
        XCTAssertTrue(camera.beginReframeEditor(countingDown: false))
    }
    #endif
}
