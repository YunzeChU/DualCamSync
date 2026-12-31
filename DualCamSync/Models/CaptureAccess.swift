import AVFoundation

/// 相机和麦克风都已授权且设备空闲时才发出一次初始化许可。
/// 设置返回后只查询授权状态，不重弹授权框。
struct CaptureAccess {
    enum Phase { case idle, requesting, waiting, ready, unsupported }
    enum Change { case unchanged, initialize, revoked, restore }
    private(set) var phase = Phase.idle
    private(set) var camera = AVAuthorizationStatus.notDetermined
    private(set) var microphone = AVAuthorizationStatus.notDetermined
    private var initialized = false

    var restricted: Bool { camera == .restricted || microphone == .restricted }

    var missing: String? {
        guard phase == .waiting else { return nil }
        let names = [(camera, "相机"), (microphone, "麦克风")]
        let limited = names.filter { $0.0 == .restricted }.map { $0.1 }.joined(separator: "和")
        let missing = names.filter { $0.0 != .restricted && $0.0 != .authorized }.map { $0.1 }.joined(separator: "和")
        var parts: [String] = []
        if !limited.isEmpty { parts.append("\(limited)权限受系统限制") }
        if !missing.isEmpty { parts.append("需要\(missing)权限") }
        return parts.isEmpty ? nil : parts.joined(separator: "，")
    }

    mutating func begin(supported: Bool) -> Bool {
        guard phase == .idle else { return false }
        phase = supported ? .requesting : .unsupported
        return supported
    }

    mutating func requestFinished() {
        if phase == .requesting { phase = .waiting }
    }

    mutating func refresh(camera: AVAuthorizationStatus, microphone: AVAuthorizationStatus,
                          active: Bool, busy: Bool) -> Change {
        guard active, !busy, phase == .waiting || phase == .ready else { return .unchanged }
        let ready = phase == .ready
        if ready, camera == .authorized, microphone == .authorized { return .unchanged }
        self.camera = camera
        self.microphone = microphone
        guard camera == .authorized, microphone == .authorized else {
            phase = .waiting
            return ready ? .revoked : .unchanged
        }
        phase = .ready
        defer { initialized = true }
        return initialized ? .restore : .initialize
    }
}
