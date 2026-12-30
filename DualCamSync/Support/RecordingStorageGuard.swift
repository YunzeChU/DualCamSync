import Foundation
import Observation

/// Forecasts are for display; the larger write budget determines the safety
/// reserve. Each entry describes one actual output file, not one camera input.
struct RecordingStorageOutput {
    let width: Int
    let height: Int
    let fps: Int
    let codec: String
    let videoBitRate: Int64?
    let explicitBitRate: Bool
    let estimatedAudioBitRate: Int64
    let audioWriteBudget: Int64

    var estimatedBytesPerSecond: Double {
        let hevc: Double = pixels >= 3840 * 2160 ? 40_000_000 : (fps > 30 ? 24_000_000 : 12_000_000)
        let fallback = codec == "hvc1" ? hevc : (codec == "avc1" ? hevc * 2 : pixels * Double(max(1, fps)) * 64)
        let video = videoBitRate.flatMap { $0 > 0 ? Double($0) : nil } ?? fallback
        return (video + Double(max(0, estimatedAudioBitRate))) / 8
    }

    private var pixels: Double { Double(max(0, width)) * Double(max(0, height)) }

    var writeBudgetBytesPerSecond: Double {
        let configured = Double(max(0, videoBitRate ?? 0))
        let hevcFloor: Double = pixels >= 3840 * 2160 ? 128_000_000 : (fps > 30 ? 64_000_000 : 32_000_000)
        let video: Double
        if explicitBitRate && codec == "hvc1" && configured > 0 {
            video = configured
        } else if codec == "hvc1" {
            video = max(configured, hevcFloor)
        } else if codec == "avc1" {
            video = max(configured, hevcFloor * 2)
        } else {
            // Never assume an unexpected ProRes/other codec has HEVC's footprint.
            // Use an uncompressed eight-byte/pixel bound until configuration is fixed.
            video = max(configured, pixels * Double(max(1, fps)) * 8 * 8)
        }
        return (video / 8 + Double(max(0, audioWriteBudget))) * 1.5
    }
}

struct RecordingStorageProfile {
    let outputs: [RecordingStorageOutput]
    /// Account for a previous take still being copied into Photos. Copies already
    /// allocated are included in free space, so this is deliberately conservative.
    var importReservation: Int64 = 0

    var estimatedBytesPerSecond: Double { outputs.reduce(0) { $0 + $1.estimatedBytesPerSecond } }
    var writeBudgetBytesPerSecond: Double { outputs.reduce(0) { $0 + $1.writeBudgetBytesPerSecond } }
}

enum RecordingStoragePolicy {
    static let mib: Int64 = 1_048_576
    struct Assessment {
        let canStart: Bool
        let isCritical: Bool
        let remainingSeconds: TimeInterval
        let safetyReserve: Int64
        let startRequirement: Int64
    }

    static func boundedBytes(_ value: Double) -> Int64 {
        guard value.isFinite, value < Double(Int64.max) else { return Int64.max }
        return value > 0 ? Int64(value.rounded(.up)) : 0
    }

    static func assess(available: Int64, profile: RecordingStorageProfile,
                       elapsed: TimeInterval = 0) -> Assessment {
        let rate = profile.writeBudgetBytesPerSecond
        // Space for sample tables grows with take length, FPS, and output count.
        let frameRate = profile.outputs.reduce(0.0) { $0 + Double(max(1, $1.fps)) }
        let metadata = Double(32 * mib) + max(0, elapsed) * frameRate * 64
        let reserve = boundedBytes(max(Double(256 * mib), rate * 8 + metadata)
            + Double(max(0, profile.importReservation)))
        let start = boundedBytes(max(Double(512 * mib), Double(reserve) + rate * 10))
        let valid = !profile.outputs.isEmpty && profile.estimatedBytesPerSecond > 0
            && profile.estimatedBytesPerSecond.isFinite
            && rate.isFinite && profile.outputs.allSatisfy { $0.width > 0 && $0.height > 0 && $0.fps > 0 }
        let usable = max(0, Double(max(0, available)) - Double(reserve))
        return .init(canStart: valid && available >= start && available > reserve,
                     isCritical: !valid || available <= reserve,
                     remainingSeconds: valid ? usable / profile.estimatedBytesPerSecond : 0,
                     safetyReserve: reserve, startRequirement: start)
    }
}

struct RecordingStorageSnapshot {
    var hint = "剩余录制时间待检查"
    var isLow = false
    var availableBytes: Int64?
    var remainingSeconds: TimeInterval?
}

/// Pure session state makes late-token, repeated-warning, and transient-read behavior
/// testable without filling a disk or starting a camera.
struct RecordingStorageSession {
    let token: Int
    private(set) var failures = 0
    private(set) var warningShown = false

    mutating func warning(for sampleToken: Int, available: Int64?,
                             profile: RecordingStorageProfile, elapsed: TimeInterval) -> String? {
        guard sampleToken == token else { return nil }
        let reason: String?
        if let available, available >= 0 {
            failures = 0
            guard RecordingStoragePolicy.assess(available: available, profile: profile,
                                                elapsed: elapsed).isCritical else {
                warningShown = false
                return nil
            }
            reason = "空间即将耗尽，仍在录制。建议尽快手动结束，避免写入失败"
        } else {
            failures += 1
            reason = failures >= 3
                ? "暂时无法检查剩余空间，录制仍在继续"
                : nil
        }
        guard !warningShown else { return nil }
        if reason != nil { warningShown = true }
        return reason
    }
}

@Observable
final class RecordingStorageGuard {
    typealias CapacityReader = (URL) throws -> Int64
    private(set) var snapshot = RecordingStorageSnapshot()
    private let capacityReader: CapacityReader
    private let outputDirectory: URL
    private let queue = DispatchQueue(label: "com.dualcamsync.storage", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var generation = UUID()
    private var session: RecordingStorageSession?
    private var importReservation: Int64 = 0

    init(outputDirectory: URL = RecordingRecoveryStore.outputDirectory,
         capacityReader: @escaping CapacityReader = RecordingStorageGuard.availableBytes) {
        self.outputDirectory = outputDirectory.resolvingSymlinksInPath()
        self.capacityReader = capacityReader
    }

    static func availableBytes(at directory: URL) throws -> Int64 {
        // Query the actual recording volume, not Documents or reclaimable capacity.
        if directory.standardizedFileURL == RecordingRecoveryStore.outputDirectory.resolvingSymlinksInPath().standardizedFileURL {
            _ = try RecordingRecoveryStore.prepareOutputDirectory()
        }
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let number = attributes[.systemFreeSize] as? NSNumber, number.int64Value >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return number.int64Value
    }

    /// One metadata query immediately before opening the writers. Ongoing queries
    /// run on the utility queue, independently of the 0.1-second UI timer.
    func reasonToDenyStart(profile: RecordingStorageProfile) -> String? {
        stop()
        guard let bytes = try? capacityReader(outputDirectory), bytes >= 0 else {
            snapshot = .init(hint: "无法检查存储空间", isLow: true)
            return "无法检查录制目录的剩余空间，请稍后重试"
        }
        updateSnapshot(bytes: bytes, profile: profile, elapsed: 0)
        guard RecordingStoragePolicy.assess(available: bytes, profile: profile).canStart else {
            snapshot.isLow = true
            return "剩余空间不足以安全开始录制，请先释放空间；待保存原片不会自动删除"
        }
        return nil
    }

    func refresh(profile: RecordingStorageProfile) {
        guard session == nil else { return }
        let current = UUID()
        generation = current
        let directory = outputDirectory
        let reader = capacityReader
        queue.async { [weak self] in
            let bytes = try? reader(directory)
            DispatchQueue.main.async {
                guard let self, self.generation == current, self.session == nil else { return }
                if let bytes, bytes >= 0 { self.updateSnapshot(bytes: bytes, profile: profile, elapsed: 0) }
                else { self.snapshot = .init(hint: "无法检查存储空间", isLow: true) }
            }
        }
    }

    func start(token: Int, profile: RecordingStorageProfile,
               onWarning: @escaping (Int, String) -> Void) {
        stop()
        session = RecordingStorageSession(token: token)
        importReservation = profile.importReservation
        let current = generation
        let began = ProcessInfo.processInfo.systemUptime
        let directory = outputDirectory
        let reader = capacityReader
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in
            let bytes = try? reader(directory)
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            DispatchQueue.main.async {
                guard let self, self.generation == current, self.session?.token == token else { return }
                var activeProfile = profile
                activeProfile.importReservation = self.importReservation
                if let bytes, bytes >= 0 { self.updateSnapshot(bytes: bytes, profile: activeProfile, elapsed: elapsed) }
                else { self.snapshot = .init(hint: "空间检查暂不可用", isLow: true) }
                if let reason = self.session?.warning(for: token, available: bytes,
                                                        profile: activeProfile, elapsed: elapsed) {
                    self.snapshot.isLow = true
                    onWarning(token, reason)
                }
            }
        }
        timer = source
        source.resume()
    }

    /// The capture settings stay frozen for this take, but Photos may finish
    /// copying an earlier take. Release only the completed reservation, without
    /// restarting the poller or resetting elapsed time and read failures.
    func updateImportReservation(_ bytes: Int64) {
        importReservation = max(0, bytes)
    }

    /// Only a real end of the take invalidates its monitoring session.
    /// Incrementing the generation rejects already-running capacity reads too.
    func stop() {
        generation = UUID()
        timer?.cancel()
        timer = nil
        session = nil
    }

    /// Photos may need another complete copy. Finalization headroom alone does
    /// not promise that import will fit; originals remain in recovery storage.
    func canImport(_ url: URL) -> Bool {
        guard let free = try? capacityReader(outputDirectory), free >= 0 else {
            snapshot = .init(hint: "无法检查空间，原片仍保留", isLow: true)
            return false
        }
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = values[.size] as? NSNumber, size.int64Value > 0 else { return false }
        let fits = Self.canImport(fileBytes: size.int64Value, available: free)
        if !fits { snapshot = .init(hint: "原片已保留，释放空间后重试保存", isLow: true, availableBytes: free) }
        return fits
    }

    static func canImport(fileBytes: Int64, available: Int64) -> Bool {
        let headroom = 256 * RecordingStoragePolicy.mib
        guard fileBytes >= 0, available >= headroom else { return false }
        return fileBytes <= available - headroom
    }

    private func updateSnapshot(bytes: Int64, profile: RecordingStorageProfile, elapsed: TimeInterval) {
        let assessment = RecordingStoragePolicy.assess(available: bytes, profile: profile, elapsed: elapsed)
        let hint = assessment.isCritical && session != nil
            ? "空间告急 · 仍在录制，请尽快收尾" : Self.durationHint(assessment.remainingSeconds)
        snapshot = .init(hint: hint,
                         isLow: assessment.isCritical || !assessment.canStart,
                         availableBytes: bytes, remainingSeconds: assessment.remainingSeconds)
    }

    static func durationHint(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "剩余空间不足以继续录制" }
        let minutes = Int(min(seconds / 60, 99_999))
        if minutes == 0 { return "空间约可录不足 1 分钟" }
        if minutes >= 60 { return "空间约可录 \(minutes / 60) 小时 \(minutes % 60) 分钟" }
        return "空间约可录 \(minutes) 分钟"
    }

    deinit { timer?.cancel() }
}
