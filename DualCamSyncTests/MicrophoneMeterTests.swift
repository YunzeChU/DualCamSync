import AVFoundation
import XCTest
@testable import DualCamSync

final class MicrophoneMeterTests: XCTestCase {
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
