import CoreVideo
import CoreMedia
import XCTest
@testable import DualCamSync

final class ModeARecorderTests: XCTestCase {
    private func pts(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 60_000)
    }

    func testStopBoundaryRequiresBothWrittenVideoSourcesAndAudio() {
        var boundary = ModeARecorder.TailBoundary(target: pts(10), audioRequired: true)
        boundary.didWriteVideo(a: pts(9.9), b: pts(9.9))
        boundary.didWriteAudio(pts(10.01))
        XCTAssertFalse(boundary.isSatisfied)
        boundary.didWriteVideo(a: pts(10.02), b: pts(9.99))
        XCTAssertFalse(boundary.isSatisfied, "An unmatched or late second route is not complete")
        boundary.didWriteVideo(a: pts(10.03), b: pts(10.02))
        XCTAssertTrue(boundary.isSatisfied)
    }

    func testStopBoundaryCannotBeSatisfiedByVideoWhileAudioIsBehind() {
        var boundary = ModeARecorder.TailBoundary(target: pts(10), audioRequired: true)
        boundary.didWriteVideo(a: pts(10), b: pts(10))
        boundary.didWriteAudio(pts(9.98))
        XCTAssertFalse(boundary.isSatisfied)
        boundary.didWriteAudio(pts(10))
        XCTAssertTrue(boundary.isSatisfied)
    }

    func testVideoOnlyStopBoundaryDoesNotWaitForNonexistentAudio() {
        var boundary = ModeARecorder.TailBoundary(target: pts(10), audioRequired: false)
        boundary.didWriteVideo(a: pts(10), b: pts(10.01))
        XCTAssertTrue(boundary.isSatisfied)
    }

    func testAudioPacketCoveringStopTimeDoesNotWaitForPostStopAudio() {
        var boundary = ModeARecorder.TailBoundary(target: pts(10), audioRequired: true)
        let end = ModeARecorder.TailBoundary.audioEnd(pts: pts(9.99), duration: pts(0.02))
        boundary.didWriteAudio(end)
        XCTAssertTrue(boundary.audioReached)
        XCTAssertFalse(boundary.isSatisfied)
        boundary.didWriteVideo(a: pts(10), b: pts(10.02))
        XCTAssertTrue(boundary.isSatisfied)
        XCTAssertEqual(ModeARecorder.TailBoundary.audioEnd(pts: pts(9.9), duration: .invalid), pts(9.9))
    }

    func testBackpressureKeepsNewestFramesWithoutEndingTheTake() {
        var queue = Array(0..<50)
        XCTAssertEqual(ModeARecorder.trimBacklog(&queue, limit: 6), 44)
        XCTAssertEqual(queue, [44, 45, 46, 47, 48, 49])
        XCTAssertEqual(ModeARecorder.trimBacklog(&queue, limit: 6), 0)
    }

    func testMissingFirstVideoTimesOutOnceAndCanRestart() throws {
        let recorder = ModeARecorder()
        let failed = expectation(description: "no first frame")
        failed.assertForOverFulfill = true
        recorder.onError = { _ in failed.fulfill() }
        try startEmpty(recorder)
        wait(for: [failed], timeout: 5)
        let restarted = expectation(description: "ready for next take")
        recorder.onFinished = { _ in restarted.fulfill() }
        try startEmpty(recorder)
        recorder.stop()
        wait(for: [restarted], timeout: 2)
    }

    func testMissingClockStopsSourcesAndReportsFailureInsteadOfEmptySuccess() throws {
        let recorder = ModeARecorder()
        let sources = expectation(description: "sources disabled on main")
        sources.assertForOverFulfill = true
        let failed = expectation(description: "unverifiable stop fails")
        failed.assertForOverFulfill = true
        recorder.onFinished = { _ in XCTFail("Missing synchronization clock cannot prove a complete tail") }
        recorder.onError = { _ in failed.fulfill() }
        try startEmpty(recorder)
        recorder.stop(atSourceTime: nil) {
            XCTAssertTrue(Thread.isMainThread)
            sources.fulfill()
        }
        wait(for: [sources, failed], timeout: 2)
    }

    func testMissingBoundaryFramesTimesOutAndDisablesSourcesOnce() throws {
        let recorder = ModeARecorder()
        let sources = expectation(description: "missing-route timeout disables sources")
        sources.assertForOverFulfill = true
        let failed = expectation(description: "missing frames cannot claim success")
        failed.assertForOverFulfill = true
        recorder.onFinished = { _ in XCTFail("No written boundary frames must not report success") }
        recorder.onError = { _ in failed.fulfill() }
        try startEmpty(recorder)
        recorder.stop(atSourceTime: pts(10)) { sources.fulfill() }
        wait(for: [sources, failed], timeout: 5)
    }

    private func startEmpty(_ recorder: ModeARecorder) throws {
        try recorder.start(outputSize: (16, 16), layout: .split, audioFormat: nil,
                           pipComposition: .default, hdr: false)
    }

    func testStopWithoutFramesCompletesOnceAndAllowsRestart() throws {
        let recorder = ModeARecorder()
        let first = expectation(description: "first empty recording")
        first.assertForOverFulfill = true
        recorder.onFinished = { urls in
            XCTAssertTrue(urls.isEmpty)
            first.fulfill()
        }
        try startEmpty(recorder)
        recorder.stop()
        recorder.stop()
        wait(for: [first], timeout: 2)
        let second = expectation(description: "second empty recording")
        recorder.onFinished = { _ in second.fulfill() }
        try startEmpty(recorder)
        recorder.stop()
        wait(for: [second], timeout: 2)
    }

    func testStopWaitsForInFlightCaptureCallbacksBeforeFinalizing() throws {
        let recorder = ModeARecorder()
        let completed = expectation(description: "empty recording finalizes after input quiescence")
        let startedAt = Date()
        recorder.onFinished = { _ in
            // A callback can be handed off by AVCapture immediately after its connection is
            // disabled. The recorder must leave a bounded window for it rather than finish
            // the writer at the stop marker.
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 0.10)
            completed.fulfill()
        }
        try startEmpty(recorder)
        recorder.stop()
        wait(for: [completed], timeout: 2)
    }

    func testAbortBeforeFirstFrameReportsOnceAndAllowsRestart() throws {
        let recorder = ModeARecorder()
        // Reuse the same recorder through repeated startup aborts. Framework
        // teardown of an unused writer must not delay its terminal callback or
        // leave a pending abort that terminates the next recording.
        for attempt in 0..<3 {
            let failed = expectation(description: "one startup error \(attempt)")
            failed.assertForOverFulfill = true
            recorder.onError = { _ in failed.fulfill() }
            try startEmpty(recorder)
            recorder.abort(error: CameraError.recordingFailed("injected failure"))
            recorder.abort(error: CameraError.recordingFailed("duplicate failure"))
            wait(for: [failed], timeout: 2)
            let finished = expectation(description: "restart \(attempt)")
            finished.assertForOverFulfill = true
            recorder.onFinished = { urls in
                XCTAssertTrue(urls.isEmpty)
                finished.fulfill()
            }
            try startEmpty(recorder)
            recorder.stop()
            wait(for: [finished], timeout: 2)
        }
    }

    func testPairingToleratesEitherArrivalOrder() {
        XCTAssertEqual(ModeARecorder.pairingDecision(a: 2, b: 2.033), .pair)
        XCTAssertEqual(ModeARecorder.pairingDecision(a: 2.033, b: 2), .pair)
    }

    func testOutOfWindowDiscardsOnlyOlderSource() {
        XCTAssertEqual(ModeARecorder.pairingDecision(a: 2, b: 2.2), .discardA)
        XCTAssertEqual(ModeARecorder.pairingDecision(a: 2.2, b: 2), .discardB)
        XCTAssertEqual(ModeARecorder.pairingDecision(a: 0, b: 0.1), .discardA)
    }

    func testVideoCaptureCallbacksAreIsolatedFromWriterDomain() {
        let recorder = ModeARecorder()
        XCTAssertFalse(recorder.videoQueueA === recorder.videoQueueB)
        XCTAssertFalse(recorder.videoQueueA === recorder.audioQueue)
        XCTAssertFalse(recorder.videoQueueB === recorder.audioQueue)
    }

    func testOverloadedVideoHandoffRetainsNewestValueAndReleasesOldBuffer() {
        var handoff = ModeARecorder.LatestVideoValue<NSObject>()
        var first: NSObject? = NSObject()
        let oldBuffer = { [weak first] in first }
        handoff.offer(first!)
        first = nil
        XCTAssertNotNil(oldBuffer())
        let newest = NSObject()
        for _ in 0..<1_000 { handoff.offer(newest) }
        XCTAssertNil(oldBuffer(), "Overload must not retain a growing queue of camera buffers")
        XCTAssertTrue(handoff.value === newest)
        XCTAssertEqual(handoff.replacements, 1_000)
    }

    func testStopWaitsForCaptureQueueMarkerBeyondGracePeriod() throws {
        let recorder = ModeARecorder()
        let captureGate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "capture callback in flight")
        recorder.videoQueueB.async {
            entered.fulfill()
            captureGate.wait()
        }
        defer { captureGate.signal() }
        wait(for: [entered], timeout: 1)
        let finished = expectation(description: "finished after capture handoff")
        let start = Date()
        recorder.onFinished = { _ in
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.28)
            finished.fulfill()
        }
        try startEmpty(recorder)
        recorder.stop()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.30) { captureGate.signal() }
        wait(for: [finished], timeout: 2)
    }

    func testHDRValidationAcceptsOnlyP010InputFormats() {
        XCTAssertEqual(ModeARecorder.validateHDRInputPixelFormat(
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), .p010)
        XCTAssertEqual(ModeARecorder.validateHDRInputPixelFormat(
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange), .p010)
        XCTAssertEqual(ModeARecorder.validateHDRInputPixelFormat(
            kCVPixelFormatType_32BGRA), .unexpectedPixelFormat(kCVPixelFormatType_32BGRA))
    }

    func testHDRPixelFormatDiagnosticIncludesFourCCAndHexValue() {
        let diagnostic = ModeARecorder.pixelFormatDiagnostic(kCVPixelFormatType_32BGRA)
        XCTAssertTrue(diagnostic.contains("BGRA"))
        XCTAssertTrue(diagnostic.contains("0x"))
    }

    func testDroppedFrameReasonUsesSystemReasonOrClearUnknownFallback() {
        XCTAssertEqual(ModeARecorder.droppedFrameReasonDescription("lateFrame"), "lateFrame")
        XCTAssertEqual(ModeARecorder.droppedFrameReasonDescription(nil), "unknown")
    }
}
