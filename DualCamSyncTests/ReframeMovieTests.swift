#if targetEnvironment(simulator)
import AVFoundation
import CoreVideo
import XCTest
@testable import DualCamSync

/// Real MP4s, a portrait transform, a second landscape clip, and a single
/// compatible audio track. No camera permission or sample library is needed.
final class ReframeMovieTests: XCTestCase {
    @MainActor
    func testTrimSwitchExportAndReadBackKeepBothOriginals() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory
            .appendingPathComponent("ReframeMovieTests-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        let output = folder.appendingPathComponent("result.mp4")
        try await writeReframeFixture(a, byte: 0, portrait: true, audio: true)
        try await writeReframeFixture(b, byte: 255, portrait: false, audio: false)
        let inputA = try Data(contentsOf: a)
        let inputB = try Data(contentsOf: b)
        let source = try await ReframeSource.open(a: a, b: b)
        XCTAssertEqual(source.sizeA, CGSize(width: 180, height: 320))
        XCTAssertEqual(source.sizeB, CGSize(width: 320, height: 180))
        XCTAssertEqual(source.audioSlot, .a)
        XCTAssertEqual(source.frameDuration, 1.0 / 30, accuracy: 0.001)

        var edit = ReframeEdit()
        edit.offsetB = .infinity
        XCTAssertThrowsError(try source.compose(edit))
        edit.offsetB = -source.durationA
        XCTAssertThrowsError(try source.compose(edit))
        edit.offsetB = source.durationB
        XCTAssertEqual(source.commonDuration(offsetB: edit.offsetB), 0)
        XCTAssertThrowsError(try source.compose(edit))
        let step = 2.0 / 30
        let earlier = try source.windows(offsetB: -step)
        let later = try source.windows(offsetB: step)
        XCTAssertEqual(earlier.0.start.seconds - later.0.start.seconds, step, accuracy: 0.0001)
        XCTAssertEqual(later.1.start.seconds - earlier.1.start.seconds, step, accuracy: 0.0001)
        edit.offsetB = step
        edit.switchTimes = [0.2, 0.199, -1, 99]
        edit.widthFraction = 0.25
        edit.center = CGPoint(x: 0.25, y: 0.25)
        let plan = try source.compose(edit)
        XCTAssertEqual(plan.switchTimes.count, 1)
        XCTAssertEqual(plan.renderSize, source.sizeA)
        XCTAssertEqual(plan.duration, source.durationB - step, accuracy: 0.0001)
        XCTAssertEqual(plan.audioSlot, .a)
        XCTAssertFalse(plan.isHDR)
        XCTAssertGreaterThan(plan.estimatedExportBytes, 0)
        let preview = plan.makePlayerItem()
        XCTAssertEqual(preview.videoComposition?.instructions.count, 2)
        XCTAssertEqual(preview.videoComposition?.renderSize, plan.renderSize)

        do {
            try await plan.exportFixture(to: a) { _ in }
            XCTFail("The original clip must never be replaced")
        } catch ReframeError.destination { }
        let cancelledURL = folder.appendingPathComponent("cancelled.mp4")
        let attempt = Task { @MainActor in
            try await plan.exportFixture(to: cancelledURL) { _ in }
        }
        attempt.cancel()
        do { try await attempt.value; XCTFail("A cancelled job must not export") }
        catch is CancellationError { }
        XCTAssertFalse(files.fileExists(atPath: cancelledURL.path))

        var progress: [Double] = []
        try await plan.exportFixture(to: output) { progress.append($0) }
        XCTAssertEqual(progress.first, 0)
        XCTAssertEqual(progress.last, 1)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(duration.seconds, plan.duration, accuracy: 0.04)
        XCTAssertEqual(audioTracks.count, 1)
        let track = try XCTUnwrap(audioTracks.first)
        let audioRange = try await track.load(.timeRange)
        XCTAssertEqual(audioRange.duration.seconds, plan.duration, accuracy: 0.04)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for index: Int64 in [2, 10] {
            let at = CMTime(value: index, timescale: 30)
            let frame = try await generator.image(at: at)
            let label = "Reframed movie at \(at.seconds)s"
            XCTAssertEqual(frame.image.width, 180, label)
            XCTAssertEqual(frame.image.height, 320, label)
            XCTAssertEqual(try SyntheticMedia.isWhite(frame.image, x: 45, y: 80),
                           index < 6, "\(label), inset")
            XCTAssertEqual(try SyntheticMedia.isWhite(frame.image, x: 85, y: 80),
                           index >= 6, "\(label), cropped inset must not leak into main")
            XCTAssertEqual(try SyntheticMedia.isWhite(frame.image, x: 45, y: 240),
                           index >= 6, "\(label), inset must not be vertically inverted")
            XCTAssertEqual(try SyntheticMedia.isWhite(frame.image, x: 135, y: 160),
                           index >= 6, "\(label), main")
        }
        XCTAssertEqual(try Data(contentsOf: a), inputA)
        XCTAssertEqual(try Data(contentsOf: b), inputB)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["A.mp4", "B.mp4", "result.mp4"])
        let reversed = try await ReframeSource.open(a: b, b: a)
        XCTAssertEqual(try reversed.compose(ReframeEdit()).audioSlot, .b)
        let silent = try await ReframeSource.open(a: b, b: b)
        XCTAssertNil(silent.audioSlot)
        XCTAssertTrue(silent.warnings.contains { $0.contains("无声") })
    }

}

extension XCTestCase {
    func writeReframeFixture(_ url: URL, byte: UInt8, portrait: Bool, audio: Bool) async throws {
        let buffer = try SyntheticMedia.solid(byte)
        try await writeReframeFixture(url, buffer: buffer, frameCount: 18, portrait: portrait, audio: audio)
    }

    func writeReframeFixture(_ url: URL, buffer: CVPixelBuffer, frameCount: Int,
                             portrait: Bool, audio: Bool) async throws {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        if portrait { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) }
        guard writer.canAdd(video) else { throw ReframeError.export }
        writer.add(video)
        let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000
        ])
        if audio {
            guard writer.canAdd(sound) else { throw ReframeError.export }
            writer.add(sound)
        }
        let times = (0..<frameCount).map { CMTime(value: Int64($0), timescale: 30) }
        let frames = try times.map { try SyntheticMedia.video(buffer, at: $0) }
        let pcm = audio ? try times.map { try SyntheticMedia.silence(at: $0) } : []
        guard writer.startWriting() else { throw writer.error ?? ReframeError.export }
        writer.startSession(atSourceTime: .zero)
        var waits = [append(frames, to: video, label: "\(url.lastPathComponent) video")]
        if audio { waits.append(append(pcm, to: sound, label: "\(url.lastPathComponent) AAC")) }
        await fulfillment(of: waits, timeout: 10)
        guard writer.status == .writing else { throw writer.error ?? ReframeError.export }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ReframeError.export }
    }

    private func append(_ samples: [CMSampleBuffer], to input: AVAssetWriterInput,
                        label: String) -> XCTestExpectation {
        let done = expectation(description: label)
        let queue = DispatchQueue(label: "com.dualcamsync.tests.reframe.\(label)")
        var index = 0
        input.requestMediaDataWhenReady(on: queue) {
            guard index < samples.count else { return }
            while input.isReadyForMoreMediaData && index < samples.count {
                if !input.append(samples[index]) {
                    XCTFail("\(label), sample \(index) was rejected")
                    index = samples.count
                    break
                }
                index += 1
            }
            if index == samples.count {
                input.markAsFinished()
                done.fulfill()
            }
        }
        return done
    }
}
#endif
