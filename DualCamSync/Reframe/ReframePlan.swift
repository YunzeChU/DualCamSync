import AVFoundation
import CoreMedia
import Foundation

extension ReframeSource {
    /// The timeline is independent of the capture session. Positions, crops,
    /// sound and cuts are resolved once and reused by playback and export.
    func compose(_ edit: ReframeEdit) throws -> ReframePlan {
        let (rangeA, rangeB) = try windows(offsetB: edit.offsetB)
        let render = CGSize(width: floor(sizeA.width / 2) * 2, height: floor(sizeA.height / 2) * 2)
        let canvas = CGRect(origin: .zero, size: render)
        let inset = edit.pipRect(in: render)
        let composition = AVMutableComposition()
        let trackA = try Self.addVideo(a, range: rangeA, to: composition, label: "A")
        let trackB = try Self.addVideo(b, range: rangeB, to: composition, label: "B")
        let audio = Self.addAudio(a, range: rangeA, to: composition) ? CameraSlot.a
            : (Self.addAudio(b, range: rangeB, to: composition) ? CameraSlot.b : nil)
        var notes = warnings
        if audioSlot != nil && audio == nil {
            notes.append("校时后的共同画面没有可用音轨，将生成无声视频。")
        }
        if audio == .b && audioSlot == .a {
            notes.append("A 路在当前片段没有可用音轨，已改用 B 路声音。")
        }

        let cuts = edit.normalizedSwitchTimes(duration: rangeA.duration.seconds, frameDuration: frameDuration)
        let boundaries = [CMTime.zero] + cuts.map {
            CMTime(seconds: $0, preferredTimescale: 60_000)
        } + [rangeA.duration]
        var primary = edit.primarySlot
        var instructions: [AVVideoCompositionInstruction] = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            guard CMTimeCompare(start, end) < 0 else { continue }
            let main = primary == .a ? (trackA, a.geometry) : (trackB, b.geometry)
            let small = primary == .a ? (trackB, b.geometry) : (trackA, a.geometry)
            let layers = [
                Self.layer(small.0, geometry: small.1, rect: inset, at: start),
                Self.layer(main.0, geometry: main.1, rect: canvas, at: start)
            ]
            let interval = CMTimeRange(start: start, end: end)
            let configuration = AVVideoCompositionInstruction.Configuration(
                layerInstructions: layers, timeRange: interval)
            instructions.append(AVVideoCompositionInstruction(configuration: configuration))
            primary = primary == .a ? .b : .a
        }
        let configuration = AVVideoComposition.Configuration(
            colorPrimaries: color == .sdr ? nil : AVVideoColorPrimaries_ITU_R_2020,
            colorTransferFunction: color.transfer,
            colorYCbCrMatrix: color == .sdr ? nil : AVVideoYCbCrMatrix_ITU_R_2020,
            frameDuration: frame, instructions: instructions, renderSize: render)
        return ReframePlan(composition: composition, video: AVVideoComposition(configuration: configuration),
                           range: CMTimeRange(start: .zero, duration: rangeA.duration),
                           switchTimes: cuts, audioSlot: audio, warnings: notes, color: color)
    }

    private static func addVideo(_ clip: ReframeClip, range: CMTimeRange,
                                 to composition: AVMutableComposition,
                                 label: String) throws -> AVMutableCompositionTrack {
        guard let track = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ReframeError.unreadable(label)
        }
        do { try track.insertTimeRange(range, of: clip.video, at: .zero) }
        catch { throw ReframeError.unreadable(label) }
        track.preferredTransform = .identity // Applied exactly once by the layer.
        return track
    }

    private static func addAudio(_ clip: ReframeClip, range: CMTimeRange,
                                 to composition: AVMutableComposition) -> Bool {
        guard let audio = clip.audio else { return false }
        let kept = CMTimeRangeGetIntersection(range, otherRange: audio.range)
        guard kept.start.isNumeric, kept.duration.isNumeric, kept.duration.seconds > 0,
              let track = composition.addMutableTrack(withMediaType: .audio,
                                                       preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        do {
            try track.insertTimeRange(kept, of: audio.track, at: CMTimeSubtract(kept.start, range.start))
            return true
        } catch {
            composition.removeTrack(track)
            return false
        }
    }

    private static func layer(_ track: AVCompositionTrack, geometry: ReframeGeometry,
                              rect: CGRect, at time: CMTime) -> AVVideoCompositionLayerInstruction {
        let placement = geometry.placement(in: rect)
        var config = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
        config.setCropRectangle(placement.crop, at: time)
        config.setTransform(placement.transform, at: time)
        return AVVideoCompositionLayerInstruction(configuration: config)
    }
}

@MainActor
final class ReframePlan {
    private let composition: AVComposition
    private let video: AVVideoComposition
    private let range: CMTimeRange
    private let color: ReframeColor
    let switchTimes: [Double]
    let audioSlot: CameraSlot?
    let warnings: [String]

    var duration: Double { range.duration.seconds }
    var renderSize: CGSize { video.renderSize }
    var isHDR: Bool { color != .sdr }
    var estimatedExportBytes: Int64 {
        // This is a capacity estimate only. Apple's export preset picks the
        // actual bitrate and may vary it from frame to frame.
        let megapixels = Double(renderSize.width * renderSize.height) / 1_000_000
        let rate = max(15, megapixels * 6.1) * max(1, 1 / video.frameDuration.seconds / 30)
        let bytes = ((rate + 0.32) * 1_000_000 / 8) * duration
        return RecordingStoragePolicy.boundedBytes(bytes)
    }

    fileprivate init(composition: AVComposition, video: AVVideoComposition, range: CMTimeRange,
                     switchTimes: [Double], audioSlot: CameraSlot?, warnings: [String], color: ReframeColor) {
        self.composition = composition
        self.video = video
        self.range = range
        self.switchTimes = switchTimes
        self.audioSlot = audioSlot
        self.warnings = warnings
        self.color = color
    }

    func makePlayerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = video
        item.forwardPlaybackEndTime = range.end
        return item
    }

    func export(to url: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        try Task.checkCancellation()
        let hevc = await AVAssetExportSession.compatibility(
            ofExportPreset: AVAssetExportPresetHEVCHighestQuality, with: composition, outputFileType: .mp4)
        try Task.checkCancellation()
        guard hevc || !isHDR else { throw ReframeError.hdr }
        try await write(to: url, preset: hevc ? AVAssetExportPresetHEVCHighestQuality
                                              : AVAssetExportPresetHighestQuality, progress: progress)
    }

    #if targetEnvironment(simulator)
    /// Simulator-only AVC fixture export; the app still uses export(to:progress:).
    func exportFixture(to url: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        guard !isHDR else { throw ReframeError.hdr }
        try await write(to: url, preset: AVAssetExportPresetHighestQuality, progress: progress)
    }
    #endif

    private func write(to url: URL, preset: String,
                       progress: @escaping @MainActor (Double) -> Void) async throws {
        try Task.checkCancellation()
        let files = FileManager.default
        guard url.isFileURL, url.pathExtension.lowercased() == "mp4",
              !files.fileExists(atPath: url.path) else { throw ReframeError.destination }
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        guard !files.fileExists(atPath: staging.path) else { throw ReframeError.destination }
        guard let session = AVAssetExportSession(asset: composition, presetName: preset),
              session.supportedFileTypes.contains(.mp4) else { throw ReframeError.export }
        session.videoComposition = video
        session.timeRange = range
        progress(0)
        let updates = Task { @MainActor in
            for await state in session.states(updateInterval: 0.2) {
                guard !Task.isCancelled else { return }
                if case .exporting(let value) = state {
                    progress(min(0.99, max(0, value.fractionCompleted)))
                }
            }
        }
        defer {
            updates.cancel()
            if files.fileExists(atPath: staging.path) { try? files.removeItem(at: staging) }
        }
        do {
            // The async export is bound to the caller's task, so cancellation
            // propagates to AVFoundation. Never publish a partially written URL.
            try await session.export(to: staging, as: .mp4)
            try Task.checkCancellation()
            try await validate(staging)
            try Task.checkCancellation()
            try files.moveItem(at: staging, to: url)
            updates.cancel()
            progress(1)
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    private func validate(_ url: URL) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ReframeError.incomplete
        }
        let (time, size, transform) = try await track.load(.timeRange, .naturalSize, .preferredTransform)
        let actual = try ReframeGeometry(size: size, transform: transform)
        guard abs(actual.oriented.width - renderSize.width) < 1,
              abs(actual.oriented.height - renderSize.height) < 1,
              time.duration.isNumeric, time.duration.seconds > 0,
              abs(time.duration.seconds - duration) <= max(0.05, video.frameDuration.seconds * 2)
        else { throw ReframeError.incomplete }
        if audioSlot != nil {
            guard let sound = try await asset.loadTracks(withMediaType: .audio).first,
                  try await sound.load(.timeRange).duration.seconds > 0 else { throw ReframeError.incomplete }
        }
        if isHDR {
            guard try await ReframeColor.read(track) == color else { throw ReframeError.hdr }
        }
    }
}
