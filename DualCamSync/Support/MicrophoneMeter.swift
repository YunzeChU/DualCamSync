import AVFoundation
import CoreMedia
import Foundation
import Observation

/// Polls the capture session's existing audio-channel meters. It never changes
/// the audio session, retains a sample buffer, or creates another microphone input.
@Observable
final class MicrophoneMeter {
    enum Status: Equatable {
        case permissionRequired, permissionDenied, noInput, inactive, interrupted, waiting, unavailable, active

        var message: String {
            switch self {
            case .permissionRequired: return "等待麦克风授权"
            case .permissionDenied: return "麦克风权限未开启"
            case .noInput: return "未找到可用麦克风输入"
            case .inactive: return "麦克风尚未启动"
            case .interrupted: return "麦克风输入已中断"
            case .waiting: return "正在等待输入电平"
            case .unavailable: return "当前输入电平不可用"
            case .active: return "输入电平"
            }
        }
    }

    struct Reading: Equatable {
        var status: Status = .inactive
        var inputName = "麦克风"
        var level: Float = 0
        var peak: Float = 0
    }

    struct Source {
        var inputName: String?
        var sessionRunning: Bool
        var interrupted: Bool
        var foreground: Bool
        var connections: [AVCaptureConnection]
    }

    private(set) var reading = Reading()
    private var timer: Timer?
    private var source: (() -> Source)?

    func start(source: @escaping () -> Source) {
        timer?.invalidate()
        self.source = source
        sample()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.sample() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        source = nil
        reading = Reading()
    }

    static func status(authorization: AVAuthorizationStatus, hasInput: Bool,
                       running: Bool, interrupted: Bool, foreground: Bool) -> Status? {
        switch authorization {
        case .notDetermined: return .permissionRequired
        case .denied, .restricted: return .permissionDenied
        case .authorized: break
        @unknown default: return .permissionDenied
        }
        if interrupted { return .interrupted }
        if !running || !foreground { return .inactive }
        if !hasInput { return .noInput }
        return nil
    }

    /// The display is a digital-input indicator, not a calibrated sound meter.
    /// A finite silent-channel reading remains valid at zero; missing/NaN values
    /// remain unavailable instead of being presented as a silent microphone.
    static func normalizedPower(_ values: [Float]) -> Float? {
        guard let power = values.filter(\.isFinite).max() else { return nil }
        return min(1, max(0, (power + 60) / 60))
    }

    private func sample() {
        guard let source else { return }
        let value = source()
        let name = value.inputName ?? "麦克风"
        if let status = Self.status(authorization: AVCaptureDevice.authorizationStatus(for: .audio),
                                    hasInput: value.inputName != nil, running: value.sessionRunning,
                                    interrupted: value.interrupted, foreground: value.foreground) {
            publish(Reading(status: status, inputName: name))
            return
        }
        // Prefer the explicit data-output tap; fall back to one existing movie
        // audio connection. Never sum duplicate representations of the same mic.
        guard let connection = value.connections.first(where: {
            $0.isEnabled && $0.isActive && !$0.audioChannels.isEmpty
        }) else {
            publish(Reading(status: .waiting, inputName: name))
            return
        }
        let channels = connection.audioChannels
        guard let level = Self.normalizedPower(channels.map(\.averagePowerLevel)) else {
            publish(Reading(status: .unavailable, inputName: name))
            return
        }
        let peak = Self.normalizedPower(channels.map(\.peakHoldLevel)) ?? level
        let previous = reading.status == .active && reading.inputName == name ? reading.level * 0.8 : 0
        let smoothed = max(level, previous)
        publish(Reading(status: .active, inputName: name,
                        level: smoothed < 0.005 ? 0 : smoothed, peak: peak))
    }

    private func publish(_ next: Reading) {
        if reading != next { reading = next }
    }

    deinit { timer?.invalidate() }
}

/// A metering-only data sink for MovieFileOutput mode. Samples are immediately
/// released on this dedicated queue; there is no writer, PCM copy, or backlog.
final class MicrophoneMeterTap: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "com.dualcamsync.microphone-meter", qos: .utility)
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {}
}
