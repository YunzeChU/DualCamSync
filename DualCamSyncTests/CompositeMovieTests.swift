#if targetEnvironment(simulator)
import AVFoundation
import CoreGraphics
import XCTest
@testable import DualCamSync

/// Exercises the real compositor, writer, AAC track, progress snapshots, stop
/// boundary, callbacks and MP4 decode. Only the camera and the device HEVC
/// encoder are replaced (synthetic samples and simulator H.264, respectively).
final class CompositeMovieTests: XCTestCase {
    private struct Frame {
        let time: CMTime
        let audio: CMSampleBuffer
        let a: CMSampleBuffer
        let b: CMSampleBuffer
    }

    // Callbacks and the test run on the main queue. A terminal error must wake
    // the current wait even when the writer can no longer report progress.
    @MainActor
    private final class TakeEvents {
        private(set) var failed = false
        private var pending: [XCTestExpectation] = []

        func expect(_ description: String) -> XCTestExpectation {
            // Standalone waits: a failed start never enters the stop phase.
            let event = XCTestExpectation(description: description)
            pending.append(event)
            return event
        }

        func receive(_ event: XCTestExpectation) {
            guard !failed else { return }
            guard let index = pending.firstIndex(where: { $0 === event }) else {
                fail("Repeated callback: \(event)")
                return
            }
            pending.remove(at: index)
            event.fulfill()
        }

        func fail(_ message: String) {
            guard !failed else { return }
            failed = true
            XCTFail(message)
            pending.forEach { $0.fulfill() }
            pending.removeAll()
        }

        func received(_ event: XCTestExpectation) -> Bool {
            !failed && !pending.contains { $0 === event }
        }
    }

    @MainActor
    func testLiveSwapAndPostStopFramesSurviveTwoSuccessiveMovies() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompositeMovieTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = ModeARecorder(simulatorFixtureFolder: folder)
        // Cold Core Media setup belongs outside both real first-frame deadlines.
        let setup = ProcessInfo.processInfo.systemUptime
        let black = try SyntheticMedia.solid(0)
        let white = try SyntheticMedia.solid(255)
        var takes: [[Frame]] = []
        for take in 1...2 {
            var frames: [Frame] = []
            for index in 0...10 {
                let ticks: Int = take * 300 + index
                let time = CMTime(value: Int64(ticks), timescale: 30)
                frames.append(Frame(time: time, audio: try SyntheticMedia.silence(at: time),
                                    a: try SyntheticMedia.video(black, at: time),
                                    b: try SyntheticMedia.video(white, at: time)))
            }
            takes.append(frames)
        }
        print("[CompositeMovieTests] fixtures ready in \(ProcessInfo.processInfo.systemUptime - setup)s")
        var movies: [URL] = []

        for (index, frames) in takes.enumerated() {
            let name = "Take \(index + 1)"
            let events = TakeEvents()
            let processed = events.expect("\(name) first batch processed on media queue")
            let started = events.expect("\(name) video accepted")
            let sealed = events.expect("\(name) both camera streams and audio reached stop")
            let finished = events.expect("\(name) MP4 finalized")
            var movie: URL?
            recorder.onStarted = { events.receive(started) }
            recorder.onFinished = { urls in
                XCTAssertEqual(urls.count, 1, name)
                movie = urls.first
                events.receive(finished)
            }
            recorder.onError = { error in
                events.fail("\(name) writer error: \(error)")
            }
            recorder.onPartialFinished = { _, error in
                events.fail("\(name) incomplete stop: \(error)")
            }
            recorder.onDegraded = { XCTFail("\(name) dropped media: \($0)") }

            func feed(_ range: ClosedRange<Int>) {
                for frame in frames[range] {
                    recorder.submitFixture(frame.audio, videoSlot: nil)
                    recorder.submitFixture(frame.a, videoSlot: .a)
                    recorder.submitFixture(frame.b, videoSlot: .b)
                }
            }
            var framing = PiPFraming()
            framing.composition.center = CGPoint(x: 0.25, y: 0.5)
            framing.composition.widthFraction = 0.2
            try recorder.start(outputSize: (320, 180), layout: .pictureInPicture,
                               audioFormat: (48_000, 1), pipComposition: framing.composition, hdr: false)
            feed(0...3)
            // The production watchdog runs on this same queue, behind any
            // in-flight Core Image render. Bound that work separately so a cold
            // simulator cannot time out the callback check before it runs.
            recorder.audioQueue.async {
                DispatchQueue.main.async { events.receive(processed) }
            }
            await fulfillment(of: [processed], timeout: 20)
            guard events.received(processed) else { return }
            await fulfillment(of: [started], timeout: 5)
            guard events.received(started) else { return }
            guard try await verifyProgress(recorder, through: frames[3].time, name: name,
                                           events: events) else { return }
            framing.primarySlot = .b
            recorder.updatePiP(framing, at: frames[4].time)
            feed(4...7)
            guard try await verifyProgress(recorder, through: frames[7].time, name: name,
                                           events: events) else { return }
            // The tap precedes the delivery of frames 8 and 9. Cutting the file
            // immediately would lose the visible tail even if the timer was right.
            recorder.stop(atSourceTime: frames[9].time) { events.receive(sealed) }
            feed(8...10)
            await fulfillment(of: [sealed, finished], timeout: 8, enforceOrder: true)
            guard events.received(sealed), events.received(finished) else { return }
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
                                name: String, events: TakeEvents) async throws -> Bool {
        let reached = events.expect("\(name) writer reached \(target.seconds)s")
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var last = RecordingProgress.Snapshot()
        @MainActor func check() {
            guard !events.failed else { return }
            recorder.readProgress { snapshot in
                last = snapshot
                if let video = snapshot[.video], let audio = snapshot[.audio],
                   video.isNumeric, audio.isNumeric,
                   CMTimeCompare(video, target) >= 0, CMTimeCompare(audio, target) > 0 {
                    events.receive(reached)
                } else if ProcessInfo.processInfo.systemUptime >= deadline {
                    events.receive(reached)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { check() }
                }
            }
        }
        check()
        await fulfillment(of: [reached], timeout: 4)
        guard events.received(reached) else { return false }
        let video = try XCTUnwrap(last[.video], "\(name) missing video progress")
        let audio = try XCTUnwrap(last[.audio], "\(name) missing audio progress")
        XCTAssertEqual(video.seconds, target.seconds, accuracy: 0.001, "\(name) video PTS")
        XCTAssertEqual(audio.seconds, target.seconds + 1.0 / 30, accuracy: 0.001, "\(name) audio end")
        return true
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
