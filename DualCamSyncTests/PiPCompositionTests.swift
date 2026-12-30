import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import DualCamSync

final class PiPCompositionTests: XCTestCase {
    func testCompositePixelsFollowSwapMovementAndScaleAcrossFrames() throws {
        // Solid black A and white B make the active source unambiguous without a device.
        func solid(_ byte: UInt8) throws -> CVPixelBuffer {
            var result: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180,
                kCVPixelFormatType_32BGRA, attributes as CFDictionary, &result), kCVReturnSuccess)
            let buffer = try XCTUnwrap(result)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<180 {
                let pixels = data.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                for x in 0..<320 {
                    pixels[x * 4] = byte
                    pixels[x * 4 + 1] = byte
                    pixels[x * 4 + 2] = byte
                    pixels[x * 4 + 3] = 255
                }
            }
            return buffer
        }
        let black = try solid(0)
        let white = try solid(255)
        let compositor = VideoCompositor()
        func sample(_ framing: PiPFraming) throws -> [Bool] {
            let output = try XCTUnwrap(compositor.composite(frameA: black, frameB: white,
                layout: .pictureInPicture, landscape: true, framing: framing,
                outputWidth: 320, outputHeight: 180))
            XCTAssertEqual(CVPixelBufferLockBaseAddress(output, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(output))
            let row = base.advanced(by: CVPixelBufferGetBytesPerRow(output) * 90)
                .assumingMemoryBound(to: UInt8.self)
            return [80, 240, 288].map { row[$0 * 4] > 127 }
        }
        var framing = PiPFraming()
        framing.composition.center = CGPoint(x: 0.25, y: 0.5)
        framing.composition.widthFraction = 0.2
        XCTAssertEqual(try sample(framing), [true, false, false])
        framing.primarySlot = .b
        XCTAssertEqual(try sample(framing), [false, true, true])
        framing.composition.center.x = 0.75
        XCTAssertEqual(try sample(framing), [true, false, true])
        framing.composition.widthFraction = 0.4
        XCTAssertEqual(try sample(framing), [true, false, false])
    }

    func testTapRequiresShortPressAndSmallFinalDisplacement() {
        XCTAssertTrue(PiPTouchOwnership.isTap(duration: 0.12, travel: 2))
        XCTAssertFalse(PiPTouchOwnership.isTap(duration: 0.6, travel: 0))
        XCTAssertFalse(PiPTouchOwnership.isTap(duration: 0.08, travel: 10))
    }

    func testSavedPiPClampsToNewCanvasAndDefaultResetRestoresPrimary() throws {
        let suite = "DualCamSyncTests.PiP.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var framing = PiPFraming(primarySlot: .b)
        framing.composition.center = CGPoint(x: -2, y: 4)
        framing.composition.widthFraction = 0.38
        framing.save(to: defaults)
        let canvas = CGSize(width: 640, height: 360)
        let saved = PiPFraming.restored(from: defaults).clamped(in: canvas)
        let rect = saved.composition.rect(in: canvas)
        XCTAssertEqual(saved.primarySlot, .b)
        XCTAssertEqual(saved.composition.widthFraction, 0.38)
        XCTAssertEqual(rect.minX, PiPComposition.edgeInset, accuracy: 0.001)
        XCTAssertEqual(rect.maxY, canvas.height - PiPComposition.edgeInset, accuracy: 0.001)
        PiPFraming().save(to: defaults)
        XCTAssertEqual(PiPFraming.restored(from: defaults), PiPFraming())
    }

    func testPreviewAndCIOutputMatchInBothOrientationsAtCanvasEdge() {
        for preview in [CGSize(width: 360, height: 640), CGSize(width: 640, height: 360)] {
            let output = CGSize(width: preview.width * 3, height: preview.height * 3)
            let value = PiPComposition(center: CGPoint(x: 1, y: 0), widthFraction: 0.41,
                                       cornerRadiusFraction: 0.15)
                .clamped(in: preview, videoHeightOverWidth: preview.height / preview.width)
            let ui = value.rect(in: preview)
            let ci = value.rect(in: output, originAtBottom: true)
            XCTAssertEqual(ci.minX, ui.minX * 3, accuracy: 0.001)
            XCTAssertEqual(ci.maxY, output.height - ui.minY * 3, accuracy: 0.001)
            XCTAssertEqual(ci.width, ui.width * 3, accuracy: 0.001)
            XCTAssertEqual(ci.height, ui.height * 3, accuracy: 0.001)
        }
    }

    func testTimelineAppliesOnlyChangesDueAtThisFrameAndResetsForNewTake() {
        func time(_ number: Int64) -> CMTime { CMTime(value: number, timescale: 30) }
        var timeline = PiPFrameTimeline()
        let swapped = PiPFraming(primarySlot: .b)
        var moved = swapped
        moved.composition.center.x = 0.6
        moved.composition.widthFraction = 0.34
        timeline.enqueue(swapped, at: time(3))
        timeline.enqueue(moved, at: time(5))
        XCTAssertEqual(timeline.framing(at: time(2)), PiPFraming())
        XCTAssertEqual(timeline.framing(at: time(3)), swapped)
        XCTAssertEqual(timeline.framing(at: time(4)), swapped)
        XCTAssertEqual(timeline.framing(at: time(5)), moved)
        var invalid = moved
        invalid.composition.widthFraction = .nan
        timeline.enqueue(invalid, at: time(6))
        XCTAssertEqual(timeline.framing(at: time(6)), moved)
        timeline.enqueue(swapped, at: time(8))
        timeline = PiPFrameTimeline()
        XCTAssertEqual(timeline.framing(at: time(9)), PiPFraming())
    }

    func testLiveEditKeepsRecordingAndGuardsStartupFinalizationAndSplit() {
        let canvas = CGSize(width: 360, height: 640)
        for mode in [RecordingMode.composite, .dualFiles] {
            let camera = CameraManager()
            camera.mode = mode
            camera.layout = .pictureInPicture
            camera.setPiPFraming(PiPFraming(), in: canvas)
            camera.isRecording = true
            camera.isStarting = true
            let swapped = PiPFraming(primarySlot: .b)
            camera.setPiPFraming(swapped, in: canvas)
            XCTAssertEqual(camera.pipFraming.primarySlot, .a)
            camera.isStarting = false
            camera.setPiPFraming(swapped, in: canvas)
            XCTAssertEqual(camera.pipFraming, swapped)
            var invalid = swapped
            invalid.composition.center.x = .infinity
            camera.setPiPFraming(invalid, in: canvas)
            XCTAssertEqual(camera.pipFraming, swapped)
            camera.setPiPFraming(PiPFraming(), in: canvas)
            XCTAssertTrue(camera.isRecording)
            XCTAssertFalse(camera.isFinalizing)
            XCTAssertEqual(camera.mode, mode)
            camera.layout = .split
            camera.setPiPFraming(swapped, in: canvas)
            XCTAssertEqual(camera.pipFraming.primarySlot, .a)
            camera.layout = .pictureInPicture
            camera.isRecording = false
            camera.isFinalizing = true
            camera.setPiPFraming(swapped, in: canvas)
            XCTAssertEqual(camera.pipFraming.primarySlot, .a)
        }
    }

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
