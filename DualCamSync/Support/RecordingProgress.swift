import CoreMedia
import Foundation

/// One instance per take, accessed only on the main thread. A wall clock can
/// drive the shutter timer, but only media time advancing proves writer progress.
struct RecordingProgress {
    enum Track: String, CaseIterable {
        case video = "合成画面"
        case audio = "声音"
        case fileA = "A 路文件"
        case fileB = "B 路文件"
    }

    /// Omitted means no such track (or the route finished). Invalid means an
    /// expected track has not yet delivered a usable time. Silence still has PTS.
    typealias Snapshot = [Track: CMTime]

    static func composite(video: CMTime?, audioEnd: CMTime?, expectsAudio: Bool) -> Snapshot {
        var progress: Snapshot = [.video: video ?? .invalid]
        if expectsAudio { progress[.audio] = audioEnd ?? .invalid }
        return progress
    }

    private struct Cursor {
        var highWaterMark: CMTime?
        var changedAt: TimeInterval
    }

    let token: Int
    private var cursors: [Track: Cursor] = [:]
    private var nextPoll: TimeInterval = 0
    private var pendingSince: TimeInterval?
    private(set) var hint: String?
    private static let delay: TimeInterval = 3

    init(token: Int) { self.token = token }

    /// Throttle requests and never pile up work behind a slow compositor.
    mutating func shouldPoll(at now: TimeInterval) -> Bool {
        if let pendingSince {
            if now - pendingSince >= Self.delay {
                hint = "暂时无法确认写入进度，请检查画面和声音"
            }
            return false
        }
        guard now >= nextPoll else { return false }
        nextPoll = now + 1
        pendingSince = now
        return true
    }

    mutating func accept(_ snapshot: Snapshot, for sampleToken: Int, at now: TimeInterval) {
        guard sampleToken == token, pendingSince != nil else { return }
        pendingSince = nil
        var stalled: [String] = []
        for track in Track.allCases {
            guard let value = snapshot[track] else {
                cursors[track] = nil
                continue
            }
            var cursor = cursors[track] ?? Cursor(changedAt: now)
            if value.isNumeric, cursor.highWaterMark.map({ CMTimeCompare(value, $0) > 0 }) ?? true {
                cursor.highWaterMark = value
                cursor.changedAt = now
            }
            if now - cursor.changedAt >= Self.delay { stalled.append(track.rawValue) }
            cursors[track] = cursor
        }
        hint = stalled.isEmpty ? nil : stalled.joined(separator: "、") + "写入进度停滞，未自动停录"
    }
}
