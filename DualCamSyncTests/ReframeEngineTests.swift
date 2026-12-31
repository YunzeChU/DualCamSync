import AVFoundation
import CoreGraphics
import XCTest
@testable import DualCamSync

final class ReframeEngineTests: XCTestCase {
    func testCutTimesAreFrameAlignedDeduplicatedAndInterior() {
        var edit = ReframeEdit()
        edit.switchTimes = [.nan, 4, 0, -1, 0.1, 0.099, 0.001, 0.999, 0.49, 0.5, .infinity]
        let result = edit.normalizedSwitchTimes(duration: 1, frameDuration: 1 / 30)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first ?? -1, 0.1, accuracy: 0.00001)
        XCTAssertEqual(result.last ?? -1, 0.5, accuracy: 0.00001)
        XCTAssertTrue(edit.normalizedSwitchTimes(duration: .nan, frameDuration: 1 / 30).isEmpty)
    }

    func testInsetClampsAndUsesSameCoordinatesAsExport() {
        var edit = ReframeEdit()
        edit.center = CGPoint(x: 4, y: -1)
        edit.widthFraction = 1
        let preview = edit.pipRect(in: CGSize(width: 180, height: 320))
        let render = edit.pipRect(in: CGSize(width: 1080, height: 1920))
        XCTAssertEqual(render.width, 1080 * PiPComposition.maximumWidthFraction, accuracy: 0.001)
        XCTAssertEqual(render.maxX, 1080 * 0.985, accuracy: 0.001)
        XCTAssertEqual(render.minY, 1920 * 0.015, accuracy: 0.001)
        XCTAssertEqual(render.minX, preview.minX * 6, accuracy: 0.001)
        XCTAssertEqual(render.maxY, preview.maxY * 6, accuracy: 0.001)
    }

    func testCropUsesSourceCoordinatesForPortraitAndMirroredInputs() throws {
        let dimensions = CGSize(width: 320, height: 180)
        let target = CGRect(x: 11, y: 29, width: 96, height: 54)
        for transform in [CGAffineTransform.identity,
                          CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0),
                          CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0),
                          CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 180, ty: 320)] {
            let model = try ReframeGeometry(size: dimensions, transform: transform)
            let placement = model.placement(in: target)
            let rendered = placement.crop.applying(placement.transform)
            XCTAssertEqual(rendered.minX, target.minX, accuracy: 0.001)
            XCTAssertEqual(rendered.maxY, target.maxY, accuracy: 0.001)
            XCTAssertEqual(rendered.width, target.width, accuracy: 0.001)
            XCTAssertEqual(rendered.height, target.height, accuracy: 0.001)
            let mapped = placement.transform
            XCTAssertEqual(mapped.a * mapped.d - mapped.b * mapped.c < 0,
                           transform.a * transform.d - transform.b * transform.c < 0)
        }
        XCTAssertThrowsError(try ReframeGeometry(size: .zero, transform: .identity))
        XCTAssertThrowsError(try ReframeGeometry(size: dimensions,
                                                transform: CGAffineTransform(scaleX: 0, y: 1)))
    }

    func testEmptyLeaderIsRemovedAndInteriorGapRejected() throws {
        let declared = CMTimeRange(start: .zero, duration: CMTime(value: 100, timescale: 10))
        let lead = CMTimeRange(start: CMTime(value: 2, timescale: 10),
                               duration: CMTime(value: 7, timescale: 10))
        let tail = CMTimeRange(start: lead.end, duration: CMTime(value: 2, timescale: 10))
        let actual = try ReframeClip.playableRange(declared, segments: [lead, tail], label: "B")
        XCTAssertEqual(actual.start.seconds, 0.2, accuracy: 0.0001)
        XCTAssertEqual(actual.duration.seconds, 0.9, accuracy: 0.0001)
        let gap = CMTimeRange(start: CMTime(value: 10, timescale: 10), duration: tail.duration)
        XCTAssertThrowsError(try ReframeClip.playableRange(declared, segments: [lead, gap], label: "B"))
        XCTAssertThrowsError(try ReframeClip.playableRange(declared, segments: [], label: "A"))
        for duration in [CMTime.invalid, .indefinite, .zero, .positiveInfinity] {
            let invalid = CMTimeRange(start: .zero, duration: duration)
            XCTAssertThrowsError(try ReframeClip.playableRange(declared, segments: [invalid, tail], label: "A"))
        }
    }

    func testAbnormalEncodedAndDisplayDimensionsAreRejectedBeforeRendering() {
        let camera = CGSize(width: 3840, height: 2160)
        XCTAssertNoThrow(try ReframeGeometry(size: camera, transform: .identity))
        XCTAssertThrowsError(try ReframeGeometry(size: CGSize(width: 9000, height: 8), transform: .identity))
        XCTAssertThrowsError(try ReframeGeometry(size: CGSize(width: 8192, height: 8192), transform: .identity))
        for transform in [CGAffineTransform(scaleX: 10, y: 10),
                          CGAffineTransform(scaleX: .greatestFiniteMagnitude, y: 1),
                          CGAffineTransform(translationX: .greatestFiniteMagnitude, y: 0)] {
            XCTAssertThrowsError(try ReframeGeometry(size: camera, transform: transform))
        }
    }

    func testFractionalRateIsNotRoundedToThirty() throws {
        let interval = CMTime(value: 1001, timescale: 30_000)
        XCTAssertEqual(try ReframeClip.frameTime(nominalRate: 29.97, minimum: interval, label: "A"), interval)
        XCTAssertEqual(try ReframeClip.frameTime(nominalRate: 60, minimum: .invalid, label: "B").seconds,
                       1.0 / 60, accuracy: 0.00001)
        XCTAssertThrowsError(try ReframeClip.frameTime(nominalRate: 0, minimum: .invalid, label: "B"))
    }

    @MainActor
    func testMissingInputIsIdentifiedWithoutReadingAnyOtherAsset() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await ReframeSource.open(a: missing, b: missing)
            XCTFail("Missing clip A must not reach the compositor")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("A 路"))
        }
    }
}
