import CoreMedia
import XCTest
@testable import DualCamSync

final class RecordingProgressTests: XCTestCase {
    private func time(_ seconds: Int64) -> CMTime { CMTime(value: seconds, timescale: 1) }

    func testSilentAudioWithAdvancingTimestampsIsHealthyButMissingAudioWarnsAndRecovers() {
        var monitor = RecordingProgress(token: 7)
        for second: Int64 in 0...6 {
            let now = Double(second)
            XCTAssertTrue(monitor.shouldPoll(at: now))
            let audio = second == 6 ? time(second) : time(min(second, 2))
            monitor.accept(RecordingProgress.composite(video: time(second), audioEnd: audio,
                                                       expectsAudio: true), for: 7, at: now)
            if second == 5 {
                XCTAssertTrue(monitor.hint?.contains("声音") == true)
                XCTAssertFalse(monitor.hint?.contains("合成画面") == true)
            } else {
                XCTAssertNil(monitor.hint)
            }
        }
    }

    func testAbsentMicrophoneIsOmittedAndBackwardVideoTimeIsNotProgress() {
        var monitor = RecordingProgress(token: 8)
        for second: Int64 in 0...4 {
            let now = Double(second)
            XCTAssertTrue(monitor.shouldPoll(at: now))
            let sample = RecordingProgress.composite(video: time(100 - second),
                                                       audioEnd: nil, expectsAudio: false)
            XCTAssertNil(sample[.audio])
            monitor.accept(sample, for: 8, at: now)
        }
        XCTAssertTrue(monitor.hint?.contains("合成画面") == true)
        XCTAssertFalse(monitor.hint?.contains("声音") == true)
    }

    func testUnknownExpectedTrackWarnsButClosingOneMovieDoesNotSuppressOtherMovie() {
        var monitor = RecordingProgress(token: 9)
        for second: Int64 in 0...7 {
            let now = Double(second)
            XCTAssertTrue(monitor.shouldPoll(at: now))
            var sample: RecordingProgress.Snapshot = [.fileB: time(min(second, 4))]
            if second < 4 { sample[.fileA] = .invalid }
            monitor.accept(sample, for: 9, at: now)
            switch second {
            case 3: XCTAssertTrue(monitor.hint?.contains("A 路文件") == true)
            case 7:
                XCTAssertTrue(monitor.hint?.contains("B 路文件") == true)
                XCTAssertFalse(monitor.hint?.contains("A 路文件") == true)
            default: XCTAssertNil(monitor.hint)
            }
        }
    }

    func testStuckReadDoesNotScheduleMoreAndPreviousTakeCannotClearIt() {
        var monitor = RecordingProgress(token: 11)
        XCTAssertTrue(monitor.shouldPoll(at: 10))
        XCTAssertFalse(monitor.shouldPoll(at: 12.9))
        XCTAssertNil(monitor.hint)
        XCTAssertFalse(monitor.shouldPoll(at: 13))
        XCTAssertNotNil(monitor.hint)
        monitor.accept([.fileA: time(1)], for: 10, at: 14)
        XCTAssertFalse(monitor.shouldPoll(at: 14))
        XCTAssertNotNil(monitor.hint)
        monitor.accept([.fileA: time(1)], for: 11, at: 14)
        XCTAssertNil(monitor.hint)
        XCTAssertTrue(monitor.shouldPoll(at: 15))
        monitor.accept([.fileA: time(2)], for: 11, at: 15)
        XCTAssertFalse(monitor.shouldPoll(at: 15.9))
    }
}
