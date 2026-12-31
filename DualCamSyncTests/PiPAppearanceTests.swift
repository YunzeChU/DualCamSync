import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import DualCamSync

final class PiPAppearanceTests: XCTestCase {
    func testPreviousSavedCompositionKeepsOriginalGeometryAndOrder() throws {
        struct OldWindow: Encodable {
            let center = CGPoint(x: 0.62, y: 0.35)
            let widthFraction: CGFloat = 0.32
            let cornerRadiusFraction: CGFloat = 0.14
        }
        struct OldFraming: Encodable {
            let composition = OldWindow()
            let primarySlot = "B"
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = OldFraming()
        defaults.set(try JSONEncoder().encode(old), forKey: "pip.framing.v1")
        var value = PiPFraming.restored(from: defaults)
        XCTAssertEqual(value.primarySlot, .b)
        XCTAssertEqual(value.composition.center, old.composition.center)
        XCTAssertEqual(value.composition.widthFraction, old.composition.widthFraction)
        XCTAssertEqual(value.composition.cornerRadiusFraction, old.composition.cornerRadiusFraction)
        XCTAssertEqual(value.composition.appearance, PiPAppearance())
        value.composition.appearance = PiPAppearance(form: .circle, border: .fine, tint: .gold,
                                                     opacity: 0.6, snapToEdges: true)
        value.save(to: defaults)
        XCTAssertEqual(PiPFraming.restored(from: defaults), value)
        var bad = value
        bad.composition.appearance.opacity = .infinity
        XCTAssertFalse(bad.isValid)
        bad.save(to: defaults)
        XCTAssertEqual(PiPFraming.restored(from: defaults), value)
    }

    func testAllShapesFitAndKeepRelativePositionRadiusAndStroke() {
        for preview in [CGSize(width: 360, height: 640), CGSize(width: 640, height: 360)] {
            let output = CGSize(width: preview.width * 3, height: preview.height * 3)
            for shape in PiPAppearance.Form.allCases {
                var framing = PiPFraming()
                framing.composition.appearance = PiPAppearance(form: shape, border: .medium)
                framing.composition.center = CGPoint(x: -2, y: 2)
                framing.composition.widthFraction = 1
                let value = framing.clamped(in: preview).composition
                let ui = value.rect(in: preview)
                let ci = value.rect(in: output, originAtBottom: true)
                XCTAssertEqual(ui.minX, 8, accuracy: 0.001)
                XCTAssertEqual(ui.maxY, preview.height - 8, accuracy: 0.001)
                XCTAssertEqual(ci.minX, ui.minX * 3, accuracy: 0.001)
                XCTAssertEqual(ci.minY, (preview.height - ui.maxY) * 3, accuracy: 0.001)
                XCTAssertEqual(ci.height, ui.height * 3, accuracy: 0.001)
                XCTAssertEqual(value.cornerRadius(for: ci.size), value.cornerRadius(for: ui.size) * 3,
                               accuracy: 0.001)
                XCTAssertEqual(value.appearance.border.width(in: ci.size),
                               value.appearance.border.width(in: ui.size) * 3, accuracy: 0.001)
                if shape.equalSides { XCTAssertEqual(ui.width, ui.height, accuracy: 0.001) }
                if shape == .circle { XCTAssertEqual(value.cornerRadius(for: ui.size), ui.width / 2) }
            }
        }
    }

    func testSnappingIsOptInAndDoesNotMoveFarEdges() {
        let canvas = CGSize(width: 640, height: 360)
        var value = PiPFraming()
        value.composition.widthFraction = 0.2
        value.composition.center = CGPoint(x: 0.13, y: 0.5)
        XCTAssertEqual(value.snappedAfterPan(in: canvas), value)
        value.composition.appearance.snapToEdges = true
        let snapped = value.snappedAfterPan(in: canvas).composition
        XCTAssertEqual(snapped.rect(in: canvas).minX, 8, accuracy: 0.001)
        XCTAssertEqual(snapped.center.y, 0.5)
        value.composition.center = CGPoint(x: 0.87, y: 0.85)
        let corner = value.snappedAfterPan(in: canvas).composition.rect(in: canvas)
        XCTAssertEqual(corner.maxX, 632, accuracy: 0.001)
        XCTAssertEqual(corner.maxY, 352, accuracy: 0.001)
    }

    func testCompositorClipsCircleAndSwitchesBorderAndOpacityDuringTake() throws {
        let dark = try SyntheticMedia.solid(0)
        let light = try SyntheticMedia.solid(255)
        let compositor = VideoCompositor()
        var value = PiPFraming()
        value.composition.center = CGPoint(x: 0.5, y: 0.5)
        value.composition.widthFraction = 0.4

        func samples() throws -> [Int] {
            let buffer = try XCTUnwrap(compositor.composite(frameA: dark, frameB: light,
                layout: .pictureInPicture, landscape: true, framing: value,
                outputWidth: 320, outputHeight: 180))
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            // 中心、左上角内侧、左侧边框内部、形状上缘内侧、主画面。
            return [(160, 90), (103, 33), (98, 90), (160, 38), (20, 90)].map { point in
                Int(base.assumingMemoryBound(to: UInt8.self)[point.1 * stride + point.0 * 4])
            }
        }
        value.composition.appearance.form = .rectangle
        XCTAssertEqual(try samples().map { $0 > 127 }, [true, false, true, false, false])
        value.composition.appearance.form = .square
        XCTAssertEqual(try samples().map { $0 > 127 }, [true, true, true, true, false])
        value.composition.appearance.form = .circle
        XCTAssertEqual(try samples().map { $0 > 127 }, [true, false, true, true, false])
        value.composition.appearance.border = .bold
        value.composition.appearance.tint = .black
        value.composition.appearance.opacity = 0.5
        let pixels = try samples()
        XCTAssertLessThan(pixels[2], 32)
        XCTAssertGreaterThan(pixels[0], 64)
        XCTAssertLessThan(pixels[0], 230)
        value.composition.appearance.tint = .white
        XCTAssertGreaterThan(try samples()[2], 225)
    }
}
