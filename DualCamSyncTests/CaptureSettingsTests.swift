import CoreLocation
import XCTest
@testable import DualCamSync

final class CaptureSettingsTests: XCTestCase {
    func testExposureCompensationShowsDirectionAndUnsignedZero() {
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(0.3), "+0.3 EV")
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(-0.7), "−0.7 EV")
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(0.02), "+0.02 EV")
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(0), "0.0 EV")
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(-0.0), "0.0 EV")
        XCTAssertEqual(CaptureSettingsPolicy.exposureLabel(.nan), "— EV")
    }

    func testLensControlsDuringRecordingDoNotUnlockFormatOrLocation() {
        let recording = CaptureSettingsPolicy(accessReady: true, outputLocked: true, lensControlsReady: true)
        XCTAssertFalse(recording.outputEditable)
        XCTAssertTrue(recording.lensEditable)
        XCTAssertTrue(recording.canResetExposure(value: 0.8, range: -2...2))
        XCTAssertFalse(recording.canResetExposure(value: 0, range: -2...2))
        XCTAssertFalse(recording.canResetExposure(value: .nan, range: -2...2))
        XCTAssertFalse(recording.canResetExposure(value: 0.8, range: 0.2...1))
        for policy in [
            CaptureSettingsPolicy(accessReady: false, outputLocked: false, lensControlsReady: true),
            CaptureSettingsPolicy(accessReady: true, outputLocked: true, lensControlsReady: false)
        ] {
            XCTAssertFalse(policy.outputEditable)
            XCTAssertFalse(policy.lensEditable)
            XCTAssertFalse(policy.canResetExposure(value: -0.5, range: -2...2))
        }
    }

    func testOnlyExplicitEnableMayRequestUndeterminedPermission() {
        var policy = RecordingLocationPolicy()
        XCTAssertEqual(policy.request(explicit: true, captureReady: true), .none)
        policy.update(enabled: true, authorization: .notDetermined)
        XCTAssertEqual(policy.request(explicit: false, captureReady: true), .none)
        XCTAssertEqual(policy.request(explicit: true, captureReady: false), .none)
        XCTAssertEqual(policy.request(explicit: true, captureReady: true), .askPermission)
        for status in [CLAuthorizationStatus.denied, .restricted] {
            policy.update(enabled: true, authorization: status)
            XCTAssertEqual(policy.request(explicit: true, captureReady: true), .none)
            XCTAssertEqual(policy.request(explicit: false, captureReady: true), .none)
        }
        for status in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            policy.update(enabled: true, authorization: status)
            XCTAssertTrue(policy.enabled, "The opt-out remains available while capture is waiting")
            XCTAssertEqual(policy.request(explicit: false, captureReady: false), .none)
            XCTAssertEqual(policy.request(explicit: false, captureReady: true), .locate)
            policy.update(enabled: false, authorization: status)
            XCTAssertEqual(policy.request(explicit: false, captureReady: true), .none)
        }
    }

    func testQueuedSecondClipCannotReuseLocationAfterPermissionOrAccuracyChanges() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let sample = point(at: start.addingTimeInterval(1))
        let later = start.addingTimeInterval(2)
        for (enabled, status, accuracy) in [
            (false, CLAuthorizationStatus.authorizedWhenInUse, CLAccuracyAuthorization.fullAccuracy),
            (true, .denied, .fullAccuracy),
            (true, .authorizedWhenInUse, .reducedAccuracy)
        ] {
            var policy = RecordingLocationPolicy()
            policy.update(enabled: true, authorization: .authorizedWhenInUse, accuracy: .fullAccuracy, now: start)
            let queued = policy.generation
            XCTAssertNotNil(policy.permitted(sample, generation: queued, now: later))
            XCTAssertFalse(policy.update(enabled: true, authorization: .authorizedWhenInUse,
                                         accuracy: .fullAccuracy, now: later))
            XCTAssertTrue(policy.update(enabled: enabled, authorization: status, accuracy: accuracy, now: later))
            XCTAssertNil(policy.permitted(sample, generation: queued, now: later))
            policy.update(enabled: true, authorization: .authorizedWhenInUse, accuracy: .fullAccuracy, now: later)
            XCTAssertNil(policy.permitted(sample, generation: queued, now: later))
            XCTAssertNil(policy.permitted(sample, generation: policy.generation, now: later),
                         "A delayed callback from before revocation must be rejected")
            XCTAssertNotNil(policy.permitted(point(at: later), generation: policy.generation, now: later))
        }
    }

    func testLocationExpiresOnTheQueueAndInvalidFixesAreNeverWritten() {
        var policy = RecordingLocationPolicy()
        let start = Date(timeIntervalSince1970: 1_000_000)
        policy.update(enabled: true, authorization: .authorizedAlways, now: start)
        let id = policy.generation
        XCTAssertNotNil(policy.permitted(point(at: start), generation: id, now: start.addingTimeInterval(599)))
        XCTAssertNil(policy.permitted(point(at: start), generation: id, now: start.addingTimeInterval(600)))
        XCTAssertNil(policy.permitted(point(at: start.addingTimeInterval(1)), generation: id, now: start))
        XCTAssertNil(policy.permitted(point(at: start, accuracy: -1), generation: id, now: start))
    }

    func testDeletionConfirmationIsBoundToTheSameLocalFileAndSaveState() {
        let selected = URL(fileURLWithPath: "/test/A.mp4")
        let other = URL(fileURLWithPath: "/test/B.mp4")
        let request = PendingVideoDeletion(url: selected, saved: false)
        XCTAssertTrue(request.canProceed(in: [other, selected], alreadySaved: false, canManage: true))
        XCTAssertFalse(request.canProceed(in: [other], alreadySaved: false, canManage: true))
        XCTAssertFalse(request.canProceed(in: [selected], alreadySaved: true, canManage: true))
        XCTAssertFalse(request.canProceed(in: [selected], alreadySaved: false, canManage: false))
    }

    private func point(at date: Date, accuracy: Double = 100) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0), altitude: 0,
                   horizontalAccuracy: accuracy, verticalAccuracy: 50, timestamp: date)
    }
}
