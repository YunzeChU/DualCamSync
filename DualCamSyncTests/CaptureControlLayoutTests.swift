import CoreMedia
import Foundation
import UIKit
import XCTest
@testable import DualCamSync

final class CaptureControlLayoutTests: XCTestCase {
    private let portrait = CaptureControlLayout(size: CGSize(width: 375, height: 667))

    private struct Screen {
        let size: CGSize
        let insets: UIEdgeInsets

        init(_ width: CGFloat, _ height: CGFloat, top: CGFloat = 0, left: CGFloat = 0,
             bottom: CGFloat = 0, right: CGFloat = 0) {
            size = CGSize(width: width, height: height)
            insets = UIEdgeInsets(top: top, left: left, bottom: bottom, right: right)
        }

        var layout: CaptureControlLayout { CaptureControlLayout(size: size, insets: insets) }
        var safeArea: CGRect { CGRect(origin: .zero, size: size).inset(by: insets) }
        var description: String { "\(size), \(insets)" }
    }

    // 同一横屏尺寸要分别覆盖缺口在左、在右和两侧同时留白的情况。
    private let screens = [
        Screen(320, 568), Screen(320, 568, top: 20), Screen(568, 320),
        Screen(375, 667), Screen(375, 667, top: 20), Screen(667, 375),
        Screen(375, 812, top: 44, bottom: 34), Screen(812, 375, left: 44, bottom: 21, right: 44),
        Screen(393, 852, top: 59, bottom: 34), Screen(852, 393, left: 59, bottom: 21, right: 59),
        Screen(430, 932, top: 59, bottom: 34), Screen(932, 430, left: 59, bottom: 21, right: 59),
        // 与导出的 iPhone 17 Pro 和 Pro Max 取景图使用相同的安全区。
        Screen(402, 874, top: 62, bottom: 34), Screen(874, 402, top: 20, left: 62, bottom: 20, right: 62),
        Screen(440, 956, top: 62, bottom: 34), Screen(956, 440, top: 20, left: 62, bottom: 20, right: 62),
        Screen(320, 568, top: 59, bottom: 34), Screen(568, 320, left: 59, bottom: 21, right: 59),
        Screen(956, 440, left: 62, bottom: 21, right: 62),
        Screen(956, 440, left: 62, bottom: 21), Screen(956, 440, bottom: 21, right: 62)
    ]

    private func square(center: CGPoint, side: CGFloat) -> CGRect {
        CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
    }

    func testEntireShutterTargetStaysInsideVideoWithTheRingCloseToTheEdge() {
        XCTAssertEqual(CaptureControlLayout.shutterDiameter, 84)
        let outerRadius = (CaptureControlLayout.shutterRingSize + CaptureControlLayout.shutterStroke) / 2
        XCTAssertEqual(CaptureControlLayout.shutterOuterRadius, outerRadius)
        for screen in screens {
            let layout = screen.layout
            let frame = layout.canvas
            let message = screen.description
            XCTAssertEqual(layout.landscape, screen.size.width > screen.size.height, message)
            XCTAssertTrue(screen.safeArea.insetBy(dx: -0.001, dy: -0.001).contains(frame), message)
            let short = min(frame.width, frame.height)
            let long = max(frame.width, frame.height)
            XCTAssertEqual(long * 9, short * 16, accuracy: 0.001, message)

            let target = square(center: layout.shutter, side: 84)
            XCTAssertTrue(frame.contains(target), message)
            XCTAssertTrue(screen.safeArea.contains(target), message)
            let fromEdge = layout.landscape ? frame.maxX - layout.shutter.x : frame.maxY - layout.shutter.y
            let visibleGap = fromEdge - outerRadius
            XCTAssertGreaterThanOrEqual(visibleGap, 14 - 0.001, message)
            XCTAssertLessThanOrEqual(visibleGap, 18 + 0.001, message)
            let center = layout.landscape ? layout.shutter.y : layout.shutter.x
            XCTAssertEqual(center, layout.landscape ? frame.midY : frame.midX, accuracy: 0.001, message)
            for recording in [false, true] {
                let panel = CapturePanelLayout(size: screen.size, insets: screen.insets, recording: recording)
                XCTAssertFalse(panel.frame.intersects(target), message)
            }
        }
    }

    func testModeStripIsSeparateFromTheLargestSafeVideoRectangle() {
        for screen in screens {
            let layout = screen.layout
            let canvas = layout.canvas
            let bar = layout.controlsFrame
            let area = screen.safeArea
            let message = screen.description
            XCTAssertTrue(area.insetBy(dx: -0.001, dy: -0.001).contains(bar), message)
            XCTAssertTrue(bar.contains(layout.modeFrame), message)
            XCTAssertGreaterThanOrEqual(layout.modeFrame.width, layout.landscape ? 48 : 88, message)
            XCTAssertGreaterThanOrEqual(layout.modeFrame.height, layout.landscape ? 88 : 48, message)
            let thickness = layout.landscape ? bar.width : bar.height
            XCTAssertEqual(thickness, 60, accuracy: 0.001, message)
            let available = layout.landscape ? area.width : area.height
            let cross = layout.landscape ? area.height : area.width
            let videoLongSide = min(available - thickness, cross * 16 / 9)
            XCTAssertEqual(max(canvas.width, canvas.height), videoLongSide, accuracy: 0.001, message)
            let gap = layout.landscape ? bar.minX - canvas.maxX : bar.minY - canvas.maxY
            XCTAssertEqual(gap, 0, accuracy: 0.001, message)
            for center in [layout.function, layout.swap] {
                let side = square(center: center, side: CaptureControlLayout.buttonDiameter)
                XCTAssertTrue(bar.contains(side), message)
                XCTAssertFalse(side.intersects(layout.modeFrame), message)
                XCTAssertFalse(side.intersects(canvas), message)
            }
        }
    }

    func testOverlayControlsRemainReachableWithLargeWindowsAndPendingVideos() {
        // 放不下完整标签时，不得把剩余按钮都堆在左上角，也不能丢掉待保存入口。
        let cases: [(Screen, PiPAppearance.Form, CGPoint)] = [
            (Screen(320, 568), .rounded, CGPoint(x: 0.5, y: 0.5)),
            (Screen(320, 568, top: 59, bottom: 34), .rectangle, CGPoint(x: 0.58, y: 0.335)),
            (Screen(568, 320, left: 59, bottom: 21, right: 59), .square, CGPoint(x: 0.5, y: 0)),
            (Screen(402, 874, top: 62, bottom: 34), .circle, CGPoint(x: 1, y: 0)),
            (Screen(956, 440, top: 20, left: 62, bottom: 20, right: 62), .rounded, .zero)
        ]
        for (screen, form, center) in cases {
            let layout = screen.layout
            var value = PiPFraming(primarySlot: .b)
            value.composition.appearance.form = form
            value.composition.widthFraction = PiPComposition.maximumWidthFraction
            value.composition.center = center
            let settled = layout.settled(value)
            let canvas = layout.canvas
            let pip = settled.composition.rect(in: canvas.size).offsetBy(dx: canvas.minX, dy: canvas.minY)
            for recording in [false, true] {
                for pending in [false, true] {
                    let overlay = layout.overlay(avoiding: settled, recording: recording, pending: pending)
                    let message = "\(screen.description), recording=\(recording), pending=\(pending)"
                    var targets = [overlay.primary, overlay.settings]
                    if pending { targets.append(overlay.pending) }
                    for target in targets {
                        XCTAssertGreaterThanOrEqual(target.width, 44, message)
                        XCTAssertGreaterThanOrEqual(target.height, 44, message)
                    }
                    var occupied = [pip, square(center: layout.shutter, side: 84)]
                    for item in targets + [overlay.meter, overlay.storage] {
                        XCTAssertFalse(item.isEmpty, message)
                        XCTAssertTrue(canvas.contains(item), message)
                        for other in occupied {
                            XCTAssertFalse(item.intersects(other), "\(message), \(item) vs \(other)")
                        }
                        occupied.append(item)
                    }
                }
            }
        }
    }

    func testShortLandscapeKeepsTheStorageEstimateWhenOnlyOneLineFits() {
        let layout = Screen(568, 320, left: 59, bottom: 21, right: 59).layout
        var pip = PiPFraming()
        pip.composition.appearance.form = .square
        pip.composition.widthFraction = 0.42
        pip.composition.center = CGPoint(x: 0.35425, y: 1)
        let settled = layout.settled(pip)
        let overlay = layout.overlay(avoiding: settled, recording: false, pending: true)
        XCTAssertEqual(overlay.storage.size, CGSize(width: 44, height: 30))
        XCTAssertTrue(layout.canvas.contains(overlay.storage))
        let rect = settled.composition.rect(in: layout.canvas.size)
        let window = rect.offsetBy(dx: layout.canvas.minX, dy: layout.canvas.minY)
        for item in [window, overlay.primary, overlay.pending, overlay.meter, overlay.settings] {
            XCTAssertFalse(overlay.storage.intersects(item))
        }
        XCTAssertFalse(overlay.storage.intersects(square(center: layout.shutter, side: 84)))
    }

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
        for (button, radius) in [(layout.shutter, CGFloat(42)), (layout.function, 24), (layout.swap, 24)] {
            let nearestX = min(box.maxX, max(box.minX, button.x))
            let nearestY = min(box.maxY, max(box.minY, button.y))
            XCTAssertGreaterThan(hypot(nearestX - button.x, nearestY - button.y), radius, file: file, line: line)
        }
        // 不能只检查小窗中心。用快门中心到圆角矩形轮廓的真实距离校验大窗和贴角情况。
        let local = settled.composition.rect(in: layout.canvas.size)
        let window = local.offsetBy(dx: layout.canvas.minX, dy: layout.canvas.minY)
        let corner = settled.composition.cornerRadius(for: local.size)
        let dx = max(0, abs(layout.shutter.x - window.midX) - (window.width / 2 - corner))
        let dy = max(0, abs(layout.shutter.y - window.midY) - (window.height / 2 - corner))
        let gap = hypot(dx, dy) - corner - CaptureControlLayout.shutterOuterRadius
        XCTAssertGreaterThanOrEqual(gap, 8 - 0.001, "\(layout.canvas), \(window)", file: file, line: line)
        XCTAssertTrue(layout.canvas.insetBy(dx: 7.999, dy: 7.999).contains(window), file: file, line: line)
        XCTAssertEqual(settled, settled.clamped(in: layout.canvas.size), file: file, line: line)
        XCTAssertEqual(settled, layout.settled(settled), file: file, line: line)
    }

    func testSmallestCircleAndSquareAtShutterCenterMoveByOnlyTheNeededDistance() {
        for form in [PiPAppearance.Form.circle, .square] {
            let original = framing(portrait, at: portrait.shutter, form: form)
            let adjusted = portrait.settled(original)
            let point = portrait.center(of: adjusted)
            XCTAssertEqual(point.x, portrait.shutter.x, accuracy: 0.001)
            let bottom = portrait.canvas.minY + adjusted.composition.rect(in: portrait.canvas.size).maxY
            XCTAssertEqual(portrait.shutter.y - CaptureControlLayout.shutterOuterRadius - bottom, 8, accuracy: 0.001)
            XCTAssertEqual(adjusted.primarySlot, original.primarySlot)
            XCTAssertEqual(adjusted.composition.appearance, original.composition.appearance)
            XCTAssertEqual(adjusted.composition.widthFraction, original.composition.widthFraction)
            check(adjusted, in: portrait)
        }
    }

    func testRotationPinchAndEdgeSnapAvoidAllButtonsAndPreserveFramingInOutput() {
        for screen in screens {
            let layout = screen.layout
            let canvas = layout.canvas.size
            let movie = layout.landscape ? CGSize(width: 1920, height: 1080) : CGSize(width: 1080, height: 1920)
            for button in [layout.shutter, layout.swap, layout.function] {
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
                        XCTAssertEqual(shown.width / canvas.width, recorded.width / movie.width, accuracy: 0.00001)
                        XCTAssertEqual(shown.height / canvas.height, recorded.height / movie.height, accuracy: 0.00001)
                        let radius = result.composition.cornerRadius(for: shown.size)
                        let renderedRadius = result.composition.cornerRadius(for: recorded.size)
                        XCTAssertEqual(radius / canvas.width, renderedRadius / movie.width, accuracy: 0.00001)
                    }
                }
            }
        }
    }

    func testNearMissMovesMinimallyAndOriginalPositionIsRetainedWhenClear() {
        let center = portrait.shutter
        // 上方比完整避让距离少 0.5 pt，无需在水平方向跳走。
        let radius = portrait.canvas.width * PiPComposition.minimumWidthFraction / 2
        let tangentY = center.y - CaptureControlLayout.shutterOuterRadius - 8 - radius
        let value = framing(portrait, at: CGPoint(x: center.x, y: tangentY + 0.5))
        let point = portrait.center(of: portrait.settled(value))
        XCTAssertEqual(point.y, tangentY, accuracy: 0.001)
        XCTAssertEqual(point.x, center.x, accuracy: 0.001)
        XCTAssertEqual(portrait.settled(PiPFraming()), PiPFraming())
        let safe = framing(portrait, at: CGPoint(x: portrait.canvas.midX, y: portrait.canvas.midY))
        XCTAssertEqual(portrait.settled(safe), safe)
    }

    func testLargeWindowsMoveClearOfTheRingWithoutChangingSourceSizeOrStyle() {
        for screen in screens {
            let layout = screen.layout
            for form in PiPAppearance.Form.allCases {
                let near = framing(layout, at: layout.shutter, form: form, width: 0.42)
                let result = layout.settled(near)
                check(result, in: layout)
                var expected = near
                expected.composition.center = result.composition.center
                XCTAssertEqual(result, expected, screen.description)
                var swapped = result
                swapped.primarySlot = .a
                XCTAssertEqual(layout.settled(swapped), swapped, screen.description)
            }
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
