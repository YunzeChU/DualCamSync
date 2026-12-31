import AVFoundation
import CoreMedia
import Foundation

enum ReframeColor: Equatable {
    case sdr, hlg, pq

    var transfer: String? {
        switch self {
        case .sdr: return nil
        case .hlg: return AVVideoTransferFunction_ITU_R_2100_HLG
        case .pq: return kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
        }
    }

    static func read(_ video: AVAssetTrack) async throws -> Self {
        let formats = try await video.load(.formatDescriptions)
        let transfers = formats.compactMap { format in
            CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                as? String
        }
        if transfers.contains(AVVideoTransferFunction_ITU_R_2100_HLG) { return .hlg }
        if transfers.contains(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { return .pq }
        let characteristics = try await video.load(.mediaCharacteristics)
        guard !characteristics.contains(.containsHDRVideo) else { throw ReframeError.hdr }
        return .sdr
    }
}

struct ReframeClip {
    let asset: AVURLAsset
    let video: AVAssetTrack
    let range: CMTimeRange
    let geometry: ReframeGeometry
    let frameDuration: CMTime
    let color: ReframeColor
    let audio: (track: AVAssetTrack, range: CMTimeRange)?

    static func read(_ url: URL, label: String) async throws -> ReframeClip {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
            throw ReframeError.unreadable(label)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            guard try await asset.load(.isComposable),
                  let video = try await asset.loadTracks(withMediaType: .video).first,
                  try await video.load(.isDecodable) else { throw ReframeError.unreadable(label) }
            let (size, transform, fps, shortest) = try await video.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration)
            let geometry = try ReframeGeometry(size: size, transform: transform)
            let declared = try await video.load(.timeRange)
            let segments = try await video.load(.segments)
            let range = try playableRange(declared, segments: segments.filter { !$0.isEmpty }
                .map { $0.timeMapping.target }, label: label)
            let frame = try frameTime(nominalRate: Double(fps), minimum: shortest, label: label)
            let color = try await ReframeColor.read(video)
            let audio = await compatibleAudio(in: asset)
            try Task.checkCancellation()
            return ReframeClip(asset: asset, video: video, range: range, geometry: geometry,
                               frameDuration: frame, color: color, audio: audio)
        } catch {
            try Task.checkCancellation()
            throw (error as? ReframeError) ?? ReframeError.unreadable(label)
        }
    }

    /// Source time zero can be an empty edit. Keep the first actual media
    /// position, trim padding at either end, and reject internal gaps.
    static func playableRange(_ declared: CMTimeRange, segments: [CMTimeRange],
                              label: String) throws -> CMTimeRange {
        func usable(_ range: CMTimeRange) -> Bool {
            range.start.isNumeric && range.duration.isNumeric && range.duration.seconds > 0 && range.end.isNumeric
        }
        guard usable(declared), let first = segments.first, usable(first) else {
            throw ReframeError.unreadable(label)
        }
        var end = first.end
        for segment in segments.dropFirst() {
            guard usable(segment), CMTimeCompare(segment.start, first.start) >= 0,
                  CMTimeCompare(segment.start, end) <= 0 else { throw ReframeError.unreadable(label) }
            end = CMTimeMaximum(end, segment.end)
        }
        let valid = CMTimeRangeGetIntersection(declared, otherRange: CMTimeRange(start: first.start, end: end))
        guard valid.start.isNumeric, valid.duration.isNumeric,
              valid.duration.seconds > 0 else { throw ReframeError.unreadable(label) }
        return valid
    }

    static func frameTime(nominalRate: Double, minimum: CMTime, label: String) throws -> CMTime {
        let nominal = nominalRate.isFinite && nominalRate > 0 ? 1 / nominalRate : 0
        // Preserve fractional rates such as 30000/1001. For variable-rate
        // material use the nominal rate, not one unusually short frame.
        if minimum.isNumeric, minimum.seconds > 0,
           nominal == 0 || abs(minimum.seconds - nominal) < nominal * 0.01 { return minimum }
        guard nominal > 0 else { throw ReframeError.unreadable(label) }
        let frame = CMTime(seconds: nominal, preferredTimescale: 60_000)
        guard frame.isNumeric, frame.value > 0 else { throw ReframeError.unreadable(label) }
        return frame
    }

    /// Prefer the compatibility track in a spatial-audio recording. Never mix
    /// two recordings of the same microphone or flatten ambisonic channels.
    private static func compatibleAudio(in asset: AVAsset) async -> (AVAssetTrack, CMTimeRange)? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return nil }
        for track in tracks {
            guard let (formats, range, decodable) = try? await track.load(
                .formatDescriptions, .timeRange, .isDecodable),
                  decodable, range.start.isNumeric, range.duration.isNumeric, range.duration.seconds > 0,
                  let format = formats.first,
                  let description = CMAudioFormatDescriptionGetStreamBasicDescription(format),
                  (1...2).contains(Int(description.pointee.mChannelsPerFrame)) else { continue }
            return (track, range)
        }
        return nil
    }
}

@MainActor
final class ReframeSource {
    let a: ReframeClip
    let b: ReframeClip
    let frame: CMTime
    let color: ReframeColor
    let warnings: [String]
    var durationA: Double { a.range.duration.seconds }
    var durationB: Double { b.range.duration.seconds }
    var sizeA: CGSize { a.geometry.oriented.size }
    var sizeB: CGSize { b.geometry.oriented.size }
    var audioSlot: CameraSlot? { a.audio != nil ? .a : (b.audio != nil ? .b : nil) }
    var frameDuration: Double { frame.seconds }
    var offsetBounds: ClosedRange<Double> {
        -max(0, durationA - frameDuration)...max(0, durationB - frameDuration)
    }

    static func open(a: URL, b: URL) async throws -> ReframeSource {
        let first = try await ReframeClip.read(a, label: "A")
        try Task.checkCancellation()
        let second = try await ReframeClip.read(b, label: "B")
        try Task.checkCancellation()
        return try ReframeSource(a: first, b: second)
    }

    private init(a: ReframeClip, b: ReframeClip) throws {
        self.a = a
        self.b = b
        frame = CMTimeMinimum(a.frameDuration, b.frameDuration)
        guard min(a.range.duration.seconds, b.range.duration.seconds) >= frame.seconds else {
            throw ReframeError.noOverlap
        }
        color = a.color == .hlg || b.color == .hlg ? .hlg
            : (a.color == .pq || b.color == .pq ? .pq : .sdr)
        var notes: [String] = []
        if color != .sdr {
            if a.color != b.color { notes.append("两段原片的动态范围不同，合成后亮度可能变化。") }
            notes.append("按 \(color == .hlg ? "HLG" : "PQ") HDR 合成，不保证保留原片的动态元数据。")
        }
        if a.audio == nil && b.audio == nil { notes.append("没有兼容的单声道或立体声音轨，将生成无声视频。") }
        warnings = notes
    }

    func commonDuration(offsetB: Double) -> Double {
        guard let ranges = try? windows(offsetB: offsetB) else { return 0 }
        return ranges.0.duration.seconds
    }

    func windows(offsetB: Double) throws -> (CMTimeRange, CMTimeRange) {
        guard offsetB.isFinite, offsetBounds.contains(offsetB) else { throw ReframeError.noOverlap }
        let skip = CMTime(seconds: abs(offsetB), preferredTimescale: 60_000)
        let trimA = offsetB < 0 ? skip : .zero
        let trimB = offsetB > 0 ? skip : .zero
        let duration = CMTimeMinimum(CMTimeSubtract(a.range.duration, trimA),
                                     CMTimeSubtract(b.range.duration, trimB))
        guard duration.isNumeric, duration.seconds > 0,
              duration.seconds + 1.0 / 60_000 >= frameDuration else { throw ReframeError.noOverlap }
        return (CMTimeRange(start: CMTimeAdd(a.range.start, trimA), duration: duration),
                CMTimeRange(start: CMTimeAdd(b.range.start, trimB), duration: duration))
    }
}
