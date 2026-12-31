#if targetEnvironment(simulator)
import AVFoundation
import CoreGraphics
import XCTest
@testable import DualCamSync

/// Exercises the real compositor, writer, AAC track, progress snapshots, stop
/// boundary, callbacks and MP4 decode. Only the camera and the device HEVC
/// encoder are replaced (synthetic samples and simulator H.264, respectively).
final class CompositeMovieTests: XCTestCase {
    @MainActor
    func testLiveSwapAndPostStopFramesSurviveTwoSuccessiveMovies() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompositeMovieTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = ModeARecorder(simulatorFixtureFolder: folder)
        let black = try SyntheticMedia.solid(0)
        let white = try SyntheticMedia.solid(255)
        var movies: [URL] = []

        for take in 1...2 {
            let name = "Take \(take)"
            let started = expectation(description: "\(name) video accepted")
            let sealed = expectation(description: "\(name) both camera streams and audio reached stop")
            let finished = expectation(description: "\(name) MP4 finalized")
            var movie: URL?
            recorder.onStarted = { started.fulfill() }
            recorder.onFinished = { urls in
                XCTAssertEqual(urls.count, 1, name)
                movie = urls.first
                finished.fulfill()
            }
            recorder.onError = { error in
                XCTFail("\(name) writer error: \(error)")
                finished.fulfill()
            }
            recorder.onPartialFinished = { _, error in
                XCTFail("\(name) incomplete stop: \(error)")
                finished.fulfill()
            }
            recorder.onDegraded = { XCTFail("\(name) dropped media: \($0)") }

            var framing = PiPFraming()
            framing.composition.center = CGPoint(x: 0.25, y: 0.5)
            framing.composition.widthFraction = 0.2
            try recorder.start(outputSize: (320, 180), layout: .pictureInPicture,
                               audioFormat: (48_000, 1), pipComposition: framing.composition, hdr: false)
            func time(_ i: Int) -> CMTime {
                CMTime(value: Int64(take * 300 + i), timescale: 30)
            }
            func feed(_ frames: ClosedRange<Int>) throws {
                for frame in frames {
                    let pts = time(frame)
                    recorder.submitFixture(try SyntheticMedia.silence(at: pts), videoSlot: nil)
                    recorder.submitFixture(try SyntheticMedia.video(black, at: pts), videoSlot: .a)
                    recorder.submitFixture(try SyntheticMedia.video(white, at: pts), videoSlot: .b)
                }
            }

            try feed(0...3)
            await fulfillment(of: [started], timeout: 5)
            try await verifyProgress(recorder, through: time(3), name: name)
            framing.primarySlot = .b
            recorder.updatePiP(framing, at: time(4))
            try feed(4...7)
            try await verifyProgress(recorder, through: time(7), name: name)
            // The tap precedes the delivery of frames 8 and 9. Cutting the file
            // immediately would lose the visible tail even if the timer was right.
            recorder.stop(atSourceTime: time(9)) { sealed.fulfill() }
            try feed(8...10)
            await fulfillment(of: [sealed, finished], timeout: 8, enforceOrder: true)
            let url = try XCTUnwrap(movie, "\(name) missing output URL")
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
            movies.append(url)
        }
        XCTAssertNotEqual(movies[0], movies[1])
        for (index, url) in movies.enumerated() {
            try await verifyMovie(url, name: "Take \(index + 1)")
        }
    }

    @MainActor
    private func verifyProgress(_ recorder: ModeARecorder, through target: CMTime,
                                name: String) async throws {
        let reached = expectation(description: "\(name) writer reached \(target.seconds)s")
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var last = RecordingProgress.Snapshot()
        func check() {
            recorder.readProgress { snapshot in
                last = snapshot
                if let video = snapshot[.video], let audio = snapshot[.audio],
                   video.isNumeric, audio.isNumeric,
                   CMTimeCompare(video, target) >= 0, CMTimeCompare(audio, target) > 0 {
                    reached.fulfill()
                } else if ProcessInfo.processInfo.systemUptime >= deadline {
                    reached.fulfill()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { check() }
                }
            }
        }
        check()
        await fulfillment(of: [reached], timeout: 4)
        let video = try XCTUnwrap(last[.video], "\(name) missing video progress")
        let audio = try XCTUnwrap(last[.audio], "\(name) missing audio progress")
        XCTAssertEqual(video.seconds, target.seconds, accuracy: 0.001, "\(name) video PTS")
        XCTAssertEqual(audio.seconds, target.seconds + 1.0 / 30, accuracy: 0.001, "\(name) audio end")
    }

    private func verifyMovie(_ url: URL, name: String) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        let video = try XCTUnwrap(videos.first, "\(name) missing video track")
        let audio = try XCTUnwrap(audios.first, "\(name) missing AAC track")
        let videoRange = try await video.load(.timeRange)
        let audioRange = try await audio.load(.timeRange)
        let stop = 9.0 / 30
        XCTAssertGreaterThan(videoRange.end.seconds, stop, "\(name) missing stop frame")
        XCTAssertLessThanOrEqual(videoRange.end.seconds, stop + 0.05, "\(name) video ran past stop")
        // AAC packetization can round the edge by a packet (1024 / 48000 s).
        XCTAssertEqual(audioRange.end.seconds, stop, accuracy: 0.03, "\(name) AAC tail")
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for frame: Int64 in [2, 6, 9] {
            let target = CMTime(value: frame, timescale: 30)
            let actual = try await generator.image(at: target)
            let label = "\(name), frame \(frame) at \(target.seconds)s"
            XCTAssertEqual(actual.actualTime.seconds, target.seconds, accuracy: 0.002, label)
            let pipWhite = try SyntheticMedia.isWhite(actual.image, x: 80, y: 90)
            let mainWhite = try SyntheticMedia.isWhite(actual.image, x: 240, y: 90)
            XCTAssertEqual(pipWhite, frame < 4, "\(label), inset")
            XCTAssertEqual(mainWhite, frame >= 4, "\(label), main")
        }
    }

}
#endif
