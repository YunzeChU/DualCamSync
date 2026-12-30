import XCTest
import UIKit
@testable import DualCamSync

final class CameraContinuityTests: XCTestCase {
    func testDeviceSpecificPreviewAngleWinsForEachFrontSensorMount() {
        for angle: CGFloat in [0, 90, 180, 270] {
            let result = CameraManager.resolvedRotation(preview: angle, capture: 270,
                                                        physical: .landscapeRight,
                                                        interface: .portrait, isFront: true)
            XCTAssertEqual(result, angle)
        }
    }

    func testUnattachedPreviewUsesCaptureAngleOnlyWhenInterfaceTracksDevice() {
        let directions: [(UIDeviceOrientation, UIInterfaceOrientation)] = [
            (.portrait, .portrait), (.portraitUpsideDown, .portraitUpsideDown),
            (.landscapeLeft, .landscapeRight), (.landscapeRight, .landscapeLeft)
        ]
        for (physical, interface) in directions {
            XCTAssertEqual(CameraManager.resolvedRotation(preview: nil, capture: 90,
                                                          physical: physical, interface: interface,
                                                          isFront: true), 90)
        }
        for physical: UIDeviceOrientation in [.faceUp, .faceDown, .unknown, .portraitUpsideDown, .landscapeLeft] {
            XCTAssertEqual(CameraManager.resolvedRotation(preview: nil, capture: 180,
                                                          physical: physical, interface: .portrait,
                                                          isFront: false), 90)
        }
    }

    func testInvalidAngleDoesNotReachConnection() {
        XCTAssertEqual(CameraManager.resolvedRotation(preview: .nan, capture: .infinity,
                                                      physical: .portrait, interface: .portrait,
                                                      isFront: true), 0)
    }

    func testOrientationRemainsFrozenUntilFinalizationCompletes() {
        let camera = CameraManager()
        camera.isStarting = true
        camera.updateInterfaceOrientation(.landscapeRight)
        XCTAssertEqual(camera.interfaceOrientation, .portrait)
        camera.isRecording = true
        camera.isStarting = false
        camera.updateInterfaceOrientation(.landscapeRight)
        XCTAssertEqual(camera.interfaceOrientation, .portrait)
        camera.isFinalizing = true
        camera.isRecording = false
        camera.updateInterfaceOrientation(.landscapeLeft)
        XCTAssertEqual(camera.interfaceOrientation, .portrait)
        camera.isFinalizing = false
        camera.updateInterfaceOrientation(.landscapeRight)
        XCTAssertEqual(camera.interfaceOrientation, .landscapeRight)
    }

    func testTemperatureAndMemoryWarningsDoNotStopOrDowngradeEitherMode() {
        for mode in [RecordingMode.composite, .dualFiles] {
            let camera = CameraManager()
            camera.mode = mode
            camera.preset = .uhd30
            camera.isRecording = true
            camera.recordingElapsed = 15.5
            let monitor = camera.systemMonitor
            monitor.updateTemperature(.serious)
            XCTAssertNotNil(camera.pressureHint)
            XCTAssertFalse(monitor.startBlocked)
            monitor.updateTemperature(.critical)
            XCTAssertTrue(monitor.startBlocked)
            XCTAssertFalse(camera.pressureHint?.contains("已停止") ?? true)
            monitor.updateTemperature(.fair)
            XCTAssertFalse(monitor.startBlocked)
            XCTAssertNil(camera.pressureHint)
            monitor.updateMemory(critical: false, warning: true)
            XCTAssertNotNil(camera.pressureHint)
            monitor.updateMemory(critical: true, warning: true)
            XCTAssertEqual(monitor.memoryLevel, .critical)
            monitor.updateMemory(critical: false, warning: false)
            XCTAssertNil(camera.pressureHint)
            XCTAssertTrue(camera.isRecording)
            XCTAssertFalse(camera.isFinalizing)
            XCTAssertEqual(camera.recordingElapsed, 15.5)
            XCTAssertEqual(camera.preset, .uhd30)
            XCTAssertEqual(camera.previewGeneration, 0)
        }
    }

    func testMissingDevicesCannotClaimFocusOrExposureLocks() {
        let camera = CameraManager()
        for slot in CameraSlot.allCases {
            XCTAssertFalse(camera.supportsFocusLock(slot))
            XCTAssertFalse(camera.supportsExposureLock(slot))
            camera.setFocusLock(true, slot: slot)
            camera.setExposureLock(true, slot: slot)
            XCTAssertFalse(camera.focusLockState[slot.index])
            XCTAssertFalse(camera.exposureLockState[slot.index])
        }
    }
}
