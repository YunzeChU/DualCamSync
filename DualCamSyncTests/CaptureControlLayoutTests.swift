import CoreMedia
import Foundation
import XCTest
@testable import DualCamSync

final class CaptureControlLayoutTests: XCTestCase {
    private let portrait = CaptureControlLayout(size: CGSize(width: 375, height: 667))

    private func framing(_ layout: CaptureControlLayout, at point: CGPoint,
                         form: PiPAppearance.Form = .circle, width: CGFloat = 0.18) -> PiPFraming {
        var value = PiPFraming(primarySlot: .b)
        value.composition.center = CGPoint(x: (point.x - layout.canvas.minX) / layout.canvas.width,
                                           y: (point.y - layout.canvas.minY) / layout.canvas.height)
        value.composition.widthFraction = width
        value.composition.appearance = PiPAppearance(form: form, border: .fine, tint: .blue,
                                                    opacity: 0.8, snapToEdges: true)
        return value
    }

    /// 独立按点到矩形的最短距离，验证 44 pt 热区不和三个按钮的实际命中圆相交。
    private func check(_ settled: PiPFraming, in layout: CaptureControlLayout,
                       file: StaticString = #filePath, line: UInt = #line) {
        let center = layout.center(of: settled)
        let box = CGRect(x: center.x - 22, y: center.y - 22, width: 44, height: 44)
        for (button, radius) in [(layout.shutter, CGFloat(42)), (layout.function, 24), (layout.settings, 24)] {
            let nearestX = min(box.maxX, max(box.minX, button.x))
            let nearestY = min(box.maxY, max(box.minY, button.y))
            XCTAssertGreaterThan(hypot(nearestX - button.x, nearestY - button.y), radius, file: file, line: line)
        }
        XCTAssertEqual(settled, settled.clamped(in: layout.canvas.size), file: file, line: line)
        XCTAssertEqual(settled, layout.settled(settled), file: file, line: line)
    }

    func testSmallestCircleAndSquareAtShutterCenterMoveByOnlyTheNeededDistance() {
        XCTAssertEqual(portrait.shutter, CGPoint(x: 187.5, y: 579))
        for form in [PiPAppearance.Form.circle, .square] {
            let original = framing(portrait, at: portrait.shutter, form: form)
            let adjusted = portrait.settled(original)
            let point = portrait.center(of: adjusted)
            XCTAssertEqual(point.x, portrait.shutter.x, accuracy: 0.001)
            XCTAssertEqual(point.y, 501.25, accuracy: 0.001)
            let bottom = portrait.canvas.minY + adjusted.composition.rect(in: portrait.canvas.size).maxY
            XCTAssertEqual(portrait.shutter.y - CaptureControlLayout.shutterOuterRadius - bottom, 8, accuracy: 0.001)
            XCTAssertEqual(adjusted.primarySlot, original.primarySlot)
            XCTAssertEqual(adjusted.composition.appearance, original.composition.appearance)
            XCTAssertEqual(adjusted.composition.widthFraction, original.composition.widthFraction)
            check(adjusted, in: portrait)
        }
    }

    func testRotationPinchAndEdgeSnapAvoidAllButtonsAndPreserveFramingInOutput() {
        let layouts = [
            portrait, CaptureControlLayout(size: CGSize(width: 667, height: 375)),
            CaptureControlLayout(size: CGSize(width: 320, height: 568)),
            CaptureControlLayout(size: CGSize(width: 568, height: 320)),
            CaptureControlLayout(size: CGSize(width: 393, height: 852), bottomInset: 34),
            CaptureControlLayout(size: CGSize(width: 852, height: 393), bottomInset: 21, rightInset: 59),
            CaptureControlLayout(size: CGSize(width: 440, height: 956), bottomInset: 34),
            CaptureControlLayout(size: CGSize(width: 956, height: 440), bottomInset: 21, rightInset: 62)
        ]
        for layout in layouts {
            let canvas = layout.canvas.size
            let movie = layout.landscape ? CGSize(width: 1920, height: 1080) : CGSize(width: 1080, height: 1920)
            for button in [layout.shutter, layout.settings, layout.function] {
                for form in PiPAppearance.Form.allCases {
                    for width: CGFloat in [0.18, 0.26, 0.42] {
                        let original = framing(layout, at: button, form: form, width: width)
                        let pinned = original.clamped(in: canvas).snappedAfterPan(in: canvas)
                        let result = layout.settled(pinned)
                        check(result, in: layout)
                        XCTAssertEqual(result.composition.widthFraction, width)
                        XCTAssertEqual(result.composition.appearance, original.composition.appearance)
                        XCTAssertEqual(result.primarySlot, .b)
                        let shown = result.composition.rect(in: canvas)
                        let recorded = result.composition.rect(in: movie, originAtBottom: true)
                        XCTAssertEqual(shown.midX / canvas.width, recorded.midX / movie.width, accuracy: 0.00001)
                        XCTAssertEqual(shown.midY / canvas.height, 1 - recorded.midY / movie.height, accuracy: 0.00001)
                    }
                }
            }
        }
    }

    func testNearMissMovesMinimallyAndOriginalPositionIsRetainedWhenClear() {
        let center = portrait.shutter
        // 上方比完整避让距离少 0.5 pt，无需在水平方向跳走。
        let value = framing(portrait, at: CGPoint(x: center.x, y: center.y - 77.25))
        let point = portrait.center(of: portrait.settled(value))
        XCTAssertEqual(point.y, center.y - 77.75, accuracy: 0.001)
        XCTAssertEqual(point.x, center.x, accuracy: 0.001)
        XCTAssertEqual(portrait.settled(PiPFraming()), PiPFraming())
        let safe = framing(portrait, at: CGPoint(x: 315, y: 110))
        XCTAssertEqual(portrait.settled(safe), safe)
    }

    func testLargeWindowsKeepTheOriginalCenterProtectionWithoutExtraClearance() {
        let center = portrait.shutter
        for form in [PiPAppearance.Form.circle, .square] {
            let near = framing(portrait, at: center, form: form, width: 0.32)
            let result = portrait.settled(near)
            let point = portrait.center(of: result)
            XCTAssertEqual(point.y, center.y - 65, accuracy: 0.001)
            XCTAssertEqual(point.x, center.x, accuracy: 0.001)
            check(result, in: portrait)
        }
    }

    func testPresetAndLegacyFramingUseSameAdaptationWithoutRewritingOriginal() throws {
        let original = framing(portrait, at: portrait.shutter)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        original.save(to: defaults)
        let restored = PiPFraming.restored(from: defaults)
        let config = ShootingConfiguration(cameraAID: "wide", cameraBID: "front", preset: .hd30,
            layout: .pictureInPicture, mode: .composite, hdr: true, spatialAudio: false,
            stabilizeA: false, stabilizeB: true, framing: restored)
        let preset = ShootingPreset(id: UUID(), name: "旅行", configuration: config)
        let transformed = portrait.adapted(preset)
        XCTAssertFalse(transformed.configuration.needsSessionChange(from: config))
        XCTAssertEqual(transformed.id, preset.id)
        XCTAssertEqual(transformed.name, preset.name)
        XCTAssertEqual(transformed.configuration.framing, portrait.settled(restored))
        XCTAssertEqual(portrait.adapted(transformed), transformed)
        XCTAssertEqual(preset.configuration.framing, original)
        XCTAssertEqual(PiPFraming.restored(from: defaults), original)
        check(transformed.configuration.framing, in: portrait)
    }

    func testFinalPositionTakesEffectAtGestureEndInTheCompositeTimeline() {
        let dragging = framing(portrait, at: portrait.shutter)
        let settled = portrait.settled(dragging)
        var timeline = PiPFrameTimeline(initial: dragging)
        let end = CMTime(value: 30, timescale: 30)
        timeline.enqueue(settled, at: end)
        XCTAssertEqual(timeline.framing(at: CMTime(value: 29, timescale: 30)), dragging)
        XCTAssertEqual(timeline.framing(at: end), settled)
        XCTAssertEqual(timeline.framing(at: CMTime(value: 31, timescale: 30)), settled)
    }
}
