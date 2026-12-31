import XCTest
@testable import DualCamSync

final class ReframeEditingTests: XCTestCase {
    func testEditingAddsSingleSwitchPerFrameAndTracksRoles() throws {
        let frame = 1.0 / 30
        var start = ReframeEdit()
        start.primarySlot = .b
        XCTAssertNil(start.addingCut(at: 0, duration: 4, frameDuration: frame))
        XCTAssertNil(start.addingCut(at: 4, duration: 4, frameDuration: frame))
        let last = try XCTUnwrap(start.addingCut(at: 3, duration: 4, frameDuration: frame))
        XCTAssertNil(last.addingCut(at: 3.01, duration: 4, frameDuration: frame))
        let both = try XCTUnwrap(last.addingCut(at: 1, duration: 4, frameDuration: frame))
        XCTAssertEqual(both.switchTimes, [1, 3])
        XCTAssertEqual(both.primary(at: 0.99), .b)
        XCTAssertEqual(both.primary(at: 1), .a)
        XCTAssertEqual(both.primary(at: 3), .b)
    }

    func testPositionAndDragMatchRenderedRectAtBothOrientations() {
        for size in [CGSize(width: 160, height: 280), CGSize(width: 280, height: 160)] {
            let first = ReframeEdit().positioned(center: CGPoint(x: -2, y: 2), width: 9)
            XCTAssertEqual(first.widthFraction, PiPComposition.maximumWidthFraction, accuracy: 0.00001)
            let moved = first.moving(by: CGSize(width: 5000, height: -5000), in: size)
            let rect = moved.pipRect(in: size)
            XCTAssertEqual(rect.midX, moved.center.x * size.width, accuracy: 0.00001)
            XCTAssertEqual(rect.midY, moved.center.y * size.height, accuracy: 0.00001)
            XCTAssertEqual(rect.maxX, size.width * 0.985, accuracy: 0.00001)
            XCTAssertEqual(rect.minY, size.height * 0.015, accuracy: 0.00001)
            XCTAssertEqual(moved.moving(by: .zero, in: .zero), moved)
            XCTAssertEqual(moved.positioned(center: .zero, width: .nan), moved)
        }
    }

    func testShorterOverlapProducesExplicitCutRemovalBeforeMutatingEdit() throws {
        let original = ReframeEdit(switchTimes: [0.5, 1, 2, 3])
        let change = try XCTUnwrap(ReframeSyncChange(edit: original, offset: -2, duration: 2, frameDuration: 0.1))
        XCTAssertEqual(change.updated.switchTimes, [0.5, 1])
        XCTAssertEqual(change.updated.offsetB, -2)
        XCTAssertEqual(change.dropped, 2)
        XCTAssertEqual(original.switchTimes.count, 4)
        XCTAssertTrue(ReframeSyncChange.description(-1).contains("跳过 A"))
        XCTAssertTrue(ReframeSyncChange.description(1).contains("跳过 B"))
        XCTAssertEqual(ReframeSyncChange.description(0), "两段从开头对齐")
        XCTAssertNil(ReframeSyncChange(edit: original, offset: .infinity, duration: 1, frameDuration: 0.1))
        XCTAssertNil(ReframeSyncChange(edit: original, offset: 4, duration: 0.01, frameDuration: 0.1))
        XCTAssertEqual(ReframeClock.label(59.999), "01:00.00")
        XCTAssertEqual(ReframeClock.label(.nan), "--:--")
    }

    func testCancellationWaitsForTaskCompletionAndCannotCancelSaving() throws {
        var work = ReframeWork()
        XCTAssertNil(work.begin(.idle))
        let first = try XCTUnwrap(work.begin(.importing))
        work.cancel()
        XCTAssertTrue(work.busy)
        XCTAssertFalse(work.canCancel)
        XCTAssertNil(work.begin(.exporting))
        work.finish(first)
        let cancelled = try XCTUnwrap(work.begin(.exporting))
        work.finish(first)
        XCTAssertTrue(work.busy)
        work.cancel()
        XCTAssertFalse(work.beginSaving(after: cancelled))
        work.finish(cancelled)
        let fresh = try XCTUnwrap(work.begin(.exporting))
        XCTAssertFalse(work.beginSaving(after: cancelled))
        XCTAssertTrue(work.beginSaving(after: fresh))
        XCTAssertFalse(work.canCancel)
        work.cancel()
        XCTAssertFalse(work.cancelling)
        XCTAssertNil(work.begin(.saving))
        work.finish(fresh)
        XCTAssertFalse(work.busy)
    }

    func testEditorNeverStopsABusyCaptureAndRestartsIdleCaptureOnlyWhenActive() {
        var state = ReframeCaptureState()
        XCTAssertFalse(state.begin(running: true, captureBusy: true, saving: false, countdown: false))
        XCTAssertFalse(state.begin(running: true, captureBusy: false, saving: true, countdown: false))
        XCTAssertFalse(state.begin(running: true, captureBusy: false, saving: false, countdown: true))
        XCTAssertFalse(state.suspended)
        XCTAssertTrue(state.begin(running: true, captureBusy: false, saving: false, countdown: false))
        XCTAssertFalse(state.begin(running: true, captureBusy: false, saving: false, countdown: false))
        XCTAssertFalse(state.requestResume(active: true, captureBusy: false))
        state.close()
        XCTAssertTrue(state.shouldRestart)
        XCTAssertFalse(state.requestResume(active: false, captureBusy: false))
        XCTAssertFalse(state.requestResume(active: true, captureBusy: true))
        XCTAssertTrue(state.requestResume(active: true, captureBusy: false))
        XCTAssertFalse(state.requestResume(active: true, captureBusy: false))
        state.finishResume(active: false)
        XCTAssertTrue(state.requestResume(active: true, captureBusy: false))
        state.finishResume(active: true)
        XCTAssertFalse(state.shouldRestart)
        XCTAssertFalse(state.suspended)
        XCTAssertTrue(state.begin(running: false, captureBusy: false, saving: false, countdown: false))
        XCTAssertFalse(state.shouldRestart)
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testManagerDoesNotInterruptStartupTakeOrFinalizationForEditor() {
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        for mode in RecordingMode.allCases {
            camera.mode = mode
            for (starting, recording, finishing) in [(true, false, false), (false, true, false), (false, false, true)] {
                camera.isStarting = starting
                camera.isRecording = recording
                camera.isFinalizing = finishing
                XCTAssertFalse(camera.beginReframeEditor(countingDown: false))
                XCTAssertEqual(camera.isStarting, starting)
                XCTAssertEqual(camera.isRecording, recording)
                XCTAssertEqual(camera.isFinalizing, finishing)
                XCTAssertEqual(camera.previewGeneration, 0)
            }
        }
    }
    #endif
}
