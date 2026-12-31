/// 编辑器和录制器不能同时占用双摄。会话的暂停和恢复在同一串行队列执行。
struct ReframeCaptureState {
    enum Phase { case camera, editor, waitingForForeground, resuming }
    private(set) var phase = Phase.camera
    private(set) var shouldRestart = false
    var suspended: Bool { phase != .camera }

    mutating func begin(running: Bool, captureBusy: Bool, saving: Bool, countdown: Bool) -> Bool {
        guard !suspended, !captureBusy, !saving, !countdown else { return false }
        shouldRestart = running
        phase = .editor
        return true
    }

    mutating func close() {
        if phase == .editor { phase = .waitingForForeground }
    }

    mutating func requestResume(active: Bool, captureBusy: Bool) -> Bool {
        guard phase == .waitingForForeground, active, !captureBusy else { return false }
        phase = .resuming
        return true
    }

    mutating func finishResume(active: Bool) {
        guard phase == .resuming else { return }
        phase = active ? .camera : .waitingForForeground
        if active { shouldRestart = false }
    }
}
