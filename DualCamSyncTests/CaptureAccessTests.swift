import AVFoundation
import XCTest
@testable import DualCamSync

final class CaptureAccessTests: XCTestCase {
    func testInitialGrantAndDuplicateCompletionsStartExactlyOnce() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        XCTAssertFalse(state.begin(supported: true))
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        XCTAssertNil(state.missing)
        state.requestFinished()
        XCTAssertTrue(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        state.requestFinished()
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        XCTAssertEqual(state.phase, .ready)
        XCTAssertNil(state.missing)
    }

    func testDenialAndRestrictionsDescribeBothInputsWithoutRepeatingPrompts() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        state.requestFinished()
        XCTAssertFalse(state.authorize(camera: .denied, microphone: .denied, active: true, busy: false))
        XCTAssertEqual(state.missing, "需要相机和麦克风权限")
        XCTAssertFalse(state.restricted)
        XCTAssertFalse(state.begin(supported: true))
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .denied, active: true, busy: false))
        XCTAssertEqual(state.missing, "需要麦克风权限")
        XCTAssertFalse(state.authorize(camera: .restricted, microphone: .denied, active: true, busy: false))
        XCTAssertEqual(state.missing, "相机权限受系统限制，需要麦克风权限")
        XCTAssertTrue(state.restricted)
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .restricted, active: true, busy: false))
        XCTAssertEqual(state.missing, "麦克风权限受系统限制")
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .notDetermined, active: true, busy: false))
        XCTAssertFalse(state.restricted)
        XCTAssertTrue(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        XCTAssertNil(state.missing)
    }

    func testReturningFromSettingsDefersUntilActiveAndNotCapturingOrEditing() {
        var state = CaptureAccess()
        XCTAssertTrue(state.begin(supported: true))
        state.requestFinished()
        XCTAssertFalse(state.authorize(camera: .denied, microphone: .authorized, active: true, busy: false))
        XCTAssertEqual(state.missing, "需要相机权限")
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: false, busy: false))
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: true))
        XCTAssertEqual(state.phase, .waiting)
        XCTAssertTrue(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
    }

    func testUnsupportedDeviceNeverRequestsAccess() {
        var state = CaptureAccess()
        XCTAssertFalse(state.begin(supported: false))
        state.requestFinished()
        XCTAssertFalse(state.authorize(camera: .authorized, microphone: .authorized, active: true, busy: false))
        XCTAssertNil(state.missing)
        XCTAssertEqual(state.phase, .unsupported)
    }

    #if DEBUG && targetEnvironment(simulator)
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
