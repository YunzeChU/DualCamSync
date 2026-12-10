import CoreGraphics
import XCTest
@testable import DualCamSync

final class PiPCompositionTests: XCTestCase {
    func testClampKeepsScaledWindowInsidePortraitCanvas() {
        let result = PiPComposition(center: CGPoint(x: 2, y: -1),
                                    widthFraction: 1,
                                    cornerRadiusFraction: 0)
            .clamped(in: CGSize(width: 390, height: 844), videoHeightOverWidth: 16.0 / 9.0)
        XCTAssertEqual(result.widthFraction, PiPComposition.maximumWidthFraction)
        let size = result.size(in: CGSize(width: 390, height: 844), videoHeightOverWidth: 16.0 / 9.0)
        XCTAssertGreaterThanOrEqual(result.center.x * 390 - size.width / 2, PiPComposition.edgeInset)
        XCTAssertLessThanOrEqual(result.center.x * 390 + size.width / 2, 390 - PiPComposition.edgeInset)
        XCTAssertGreaterThanOrEqual(result.center.y * 844 - size.height / 2, PiPComposition.edgeInset)
        XCTAssertLessThanOrEqual(result.center.y * 844 + size.height / 2, 844 - PiPComposition.edgeInset)
    }

    func testSameNormalizedWidthUsesSameVideoAspectInPreviewAndOutput() {
        let composition = PiPComposition(center: CGPoint(x: 0.5, y: 0.5),
                                         widthFraction: 0.26,
                                         cornerRadiusFraction: 0)
        let preview = composition.size(in: CGSize(width: 390, height: 844), videoHeightOverWidth: 16.0 / 9.0)
        let output = composition.size(in: CGSize(width: 1080, height: 1920), videoHeightOverWidth: 16.0 / 9.0)
        XCTAssertEqual(preview.height / preview.width, output.height / output.width, accuracy: 0.0001)
        XCTAssertEqual(preview.width / 390, output.width / 1080, accuracy: 0.0001)
    }

    func testTwoFingerOwnershipNeverFallsBackToPanUntilAllTouchesLeave() {
        var ownership = PiPTouchOwnership()
        XCTAssertEqual(ownership.update(touchCount: 1, translationMagnitude: 20), .pan)
        XCTAssertEqual(ownership.update(touchCount: 2, translationMagnitude: 20), .scale)
        XCTAssertNil(ownership.finishIfAllTouchesEnded(1))
        XCTAssertEqual(ownership.update(touchCount: 1, translationMagnitude: 50), .scale)
        XCTAssertEqual(ownership.finishIfAllTouchesEnded(0), .scale)
        XCTAssertEqual(ownership.update(touchCount: 1, translationMagnitude: 0), .pending)
    }
}
