import AVFoundation
import UIKit
import XCTest
@testable import DualCamSync

final class MicrophoneMeterTests: XCTestCase {
    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testAppLifecycleLeavesRecorderAudioUntouchedAcrossBothModes() {
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        for mode in RecordingMode.allCases {
            camera.mode = mode
            for (starting, recording, finalizing) in [
                (true, false, false), (true, true, false), (false, true, false), (false, false, true)
            ] {
                camera.isStarting = starting
                camera.isRecording = recording
                camera.isFinalizing = finalizing
                for state in [UIApplication.State.background, .inactive, .active] {
                    XCTAssertNil(camera.previewMeterConnectionTarget(state: state, running: true, interrupted: false),
                                 "\(mode) must not write the audio connection during a take, even on resume")
                }
            }
        }
    }

    @MainActor
    func testOnlyIdleRunningPreviewMayRestoreAudioOrSuspendTheDedicatedTap() {
        let camera = CameraManager(previewOnly: true)
        camera.configureDeniedPreviewForTesting()
        XCTAssertNil(camera.previewMeterConnectionTarget(state: .active, running: true, interrupted: false))
        camera.configureLensPreviewForTesting()
        for mode in RecordingMode.allCases {
            camera.mode = mode
            XCTAssertEqual(camera.previewMeterConnectionTarget(state: .active, running: true, interrupted: false), true)
            XCTAssertNil(camera.previewMeterConnectionTarget(state: .active, running: false, interrupted: false))
            XCTAssertNil(camera.previewMeterConnectionTarget(state: .active, running: true, interrupted: true))
            XCTAssertNil(camera.previewMeterConnectionTarget(state: .inactive, running: true, interrupted: false))
            let background = camera.previewMeterConnectionTarget(state: .background, running: true, interrupted: false)
            if mode == .dualFiles { XCTAssertEqual(background, false) } else { XCTAssertNil(background) }
        }
        XCTAssertTrue(camera.beginReframeEditor(countingDown: false))
        XCTAssertNil(camera.previewMeterConnectionTarget(state: .active, running: true, interrupted: false))
    }
    #endif

    func testSilenceIsValidButMissingSamplesAreUnavailable() {
        XCTAssertEqual(MicrophoneMeter.normalizedPower([-160]), 0)
        XCTAssertNil(MicrophoneMeter.normalizedPower([]))
        XCTAssertNil(MicrophoneMeter.normalizedPower([.nan, .infinity]))
    }

    func testPowerUsesLoudestFiniteChannelAndClampsRange() {
        XCTAssertEqual(MicrophoneMeter.normalizedPower([-60, -30]), 0.5)
        XCTAssertEqual(MicrophoneMeter.normalizedPower([3]), 1)
        XCTAssertEqual(MicrophoneMeter.normalizedPower([.nan, -60]), 0)
    }

    func testAuthorizationAndMissingInputRemainDistinct() {
        XCTAssertEqual(MicrophoneMeter.status(authorization: .denied, hasInput: false,
            running: false, interrupted: false, foreground: true), .permissionDenied)
        XCTAssertEqual(MicrophoneMeter.status(authorization: .notDetermined, hasInput: false,
            running: false, interrupted: false, foreground: true), .permissionRequired)
        XCTAssertEqual(MicrophoneMeter.status(authorization: .authorized, hasInput: false,
            running: true, interrupted: false, foreground: true), .noInput)
        XCTAssertEqual(MicrophoneMeter.status(authorization: .authorized, hasInput: true,
            running: true, interrupted: true, foreground: true), .interrupted)
        XCTAssertNil(MicrophoneMeter.status(authorization: .authorized, hasInput: true,
            running: true, interrupted: false, foreground: true))
    }
}
