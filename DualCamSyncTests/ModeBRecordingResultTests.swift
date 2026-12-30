import AVFoundation
import XCTest
@testable import DualCamSync

final class ModeBRecordingResultTests: XCTestCase {
    private let urls = [URL(fileURLWithPath: "/tmp/segment_A.mp4"),
                        URL(fileURLWithPath: "/tmp/segment_B.mp4")]

    func testBothCompletionOrdersYieldOneOrderedPair() throws {
        for first in [0, 1] {
            var state = ModeBRecorder.CompletionState(urls: urls)
            let initial = try XCTUnwrap(state.finish(index: first, url: urls[first], error: nil))
            XCTAssertNil(initial.result)
            XCTAssertNil(initial.failedRoute)
            XCTAssertEqual(state.openRoutes, [1 - first])
            let second = 1 - first
            let result = try XCTUnwrap(state.finish(index: second, url: urls[second], error: nil)?.result)
            XCTAssertEqual(result.successURLs, urls)
            XCTAssertTrue(result.failedURLs.isEmpty)
            XCTAssertNil(result.error)
            XCTAssertNil(state.finish(index: second, url: urls[second], error: nil))
        }
    }

    func testStaleURLAndDuplicateCallbackCannotFinishNextSegment() throws {
        var state = ModeBRecorder.CompletionState(urls: urls)
        XCTAssertNil(state.finish(index: 0, url: URL(fileURLWithPath: "/tmp/old_A.mp4"), error: nil))
        XCTAssertNil(state.finish(index: 2, url: urls[0], error: nil))
        _ = state.finish(index: 0, url: urls[0], error: nil)
        XCTAssertNil(state.finish(index: 0, url: urls[0], error: CameraError.recordingFailed("late error")))
        let result = try XCTUnwrap(state.finish(index: 1, url: urls[1], error: nil)?.result)
        XCTAssertEqual(result.successURLs, urls)
        XCTAssertNil(result.error)
    }

    func testFirstFailureLeavesPeerOpenAndPreservesItsSuccessfulFile() throws {
        var state = ModeBRecorder.CompletionState(urls: urls)
        let error = NSError(domain: "test", code: 7)
        let first = try XCTUnwrap(state.finish(index: 0, url: urls[0], error: error))
        XCTAssertEqual(first.failedRoute, 0)
        XCTAssertEqual(state.openRoutes, [1])
        XCTAssertNil(first.result)
        let second = try XCTUnwrap(state.finish(index: 1, url: urls[1], error: nil))
        XCTAssertNil(second.failedRoute)
        XCTAssertTrue(state.openRoutes.isEmpty)
        let result = try XCTUnwrap(second.result)
        XCTAssertEqual(result.successURLs, [urls[1]])
        XCTAssertEqual(result.failedURLs, [urls[0]])
        XCTAssertEqual((result.error as NSError?)?.code, 7)
    }

    func testLateFailureNeverStopsAlreadyCompletedPeer() throws {
        var state = ModeBRecorder.CompletionState(urls: urls)
        _ = state.finish(index: 0, url: urls[0], error: nil)
        let terminal = try XCTUnwrap(state.finish(index: 1, url: urls[1],
                                                error: NSError(domain: "test", code: 8)))
        XCTAssertNil(terminal.failedRoute)
        XCTAssertTrue(state.openRoutes.isEmpty)
        XCTAssertEqual(terminal.result?.successURLs, [urls[0]])
        XCTAssertEqual(terminal.result?.failedURLs, [urls[1]])
    }

    func testAbortPreservesFirstErrorAndBothUsableFiles() throws {
        var state = ModeBRecorder.CompletionState(urls: urls)
        state.abort(error: NSError(domain: "test", code: 10))
        state.abort(error: NSError(domain: "test", code: 11))
        _ = state.finish(index: 1, url: urls[1], error: nil)
        let result = try XCTUnwrap(state.finish(index: 0, url: urls[0], error: nil)?.result)
        XCTAssertEqual(result.successURLs, urls)
        XCTAssertTrue(result.failedURLs.isEmpty)
        XCTAssertEqual((result.error as NSError?)?.code, 10)
    }

    func testMarkedUsableMovieDoesNotTriggerPeerStop() throws {
        var state = ModeBRecorder.CompletionState(urls: urls)
        let warning = NSError(domain: AVFoundationErrorDomain, code: -11807,
                              userInfo: [AVErrorRecordingSuccessfullyFinishedKey: true])
        let first = try XCTUnwrap(state.finish(index: 0, url: urls[0], error: warning))
        XCTAssertNil(first.failedRoute)
        XCTAssertEqual(state.openRoutes, [1])
        let result = try XCTUnwrap(state.finish(index: 1, url: urls[1], error: nil)?.result)
        XCTAssertEqual(result.successURLs, urls)
        XCTAssertNil(result.error)
    }

    func testNoErrorIsSuccessful() {
        XCTAssertTrue(ModeBRecorder.recordingSucceeded(error: nil))
    }

    func testFrameworkErrorMayStillRepresentUsableMovie() {
        let error = NSError(domain: AVFoundationErrorDomain, code: -11807,
                            userInfo: [AVErrorRecordingSuccessfullyFinishedKey: NSNumber(value: true)])
        XCTAssertTrue(ModeBRecorder.recordingSucceeded(error: error))
    }

    func testUnmarkedAndExplicitFailureAreNotSuccessful() {
        XCTAssertFalse(ModeBRecorder.recordingSucceeded(
            error: NSError(domain: AVFoundationErrorDomain, code: -11800)))
        XCTAssertFalse(ModeBRecorder.recordingSucceeded(
            error: NSError(domain: AVFoundationErrorDomain, code: -11800,
                           userInfo: [AVErrorRecordingSuccessfullyFinishedKey: NSNumber(value: false)])))
    }
}
