import CoreGraphics
import Foundation

extension ReframeEdit {
    /// 统一夹紧拖动和缩放后的中心，避免显示位置和下一次拖动的起点不同。
    func positioned(center: CGPoint, width: CGFloat) -> Self {
        guard center.x.isFinite, center.y.isFinite, width.isFinite else { return self }
        var result = self
        result.center = center
        result.widthFraction = width
        let rect = result.pipRect(in: CGSize(width: 1, height: 1))
        result.center = CGPoint(x: rect.midX, y: rect.midY)
        result.widthFraction = rect.width
        return result
    }

    func moving(by translation: CGSize, in canvas: CGSize) -> Self {
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0 else { return self }
        let rect = pipRect(in: canvas)
        let point = CGPoint(x: (rect.midX + translation.width) / canvas.width,
                            y: (rect.midY + translation.height) / canvas.height)
        return positioned(center: point, width: widthFraction)
    }

    func primary(at time: Double) -> CameraSlot {
        let count = switchTimes.prefix { $0 <= time + 0.000001 }.count
        return count.isMultiple(of: 2) ? primarySlot : (primarySlot == .a ? .b : .a)
    }

    func addingCut(at time: Double, duration: Double, frameDuration: Double) -> Self? {
        var result = self
        result.switchTimes.append(time)
        result.switchTimes = result.normalizedSwitchTimes(duration: duration, frameDuration: frameDuration)
        return result.switchTimes.count > switchTimes.count ? result : nil
    }
}

struct ReframeSyncChange: Identifiable {
    let id = UUID()
    let updated: ReframeEdit
    let dropped: Int
    let duration: Double

    init?(edit: ReframeEdit, offset: Double, duration: Double, frameDuration: Double) {
        guard offset.isFinite, duration.isFinite, frameDuration.isFinite,
              frameDuration > 0, duration + 1.0 / 60_000 >= frameDuration else { return nil }
        var result = edit
        result.offsetB = offset
        result.switchTimes = edit.normalizedSwitchTimes(duration: duration, frameDuration: frameDuration)
        self.updated = result
        self.dropped = edit.switchTimes.count - result.switchTimes.count
        self.duration = duration
    }

    static func description(_ offset: Double) -> String {
        guard offset.isFinite, abs(offset) >= 0.00001 else { return "两段从开头对齐" }
        return "跳过 \(offset > 0 ? "B" : "A") 开头 \(String(format: "%.3f", abs(offset))) 秒"
    }
}

/// 取消只发请求，不立即释放文件。等待实际导入或导出任务返回后才能继续。
struct ReframeWork {
    enum Phase { case idle, importing, exporting, saving }
    private(set) var phase: Phase = .idle
    private(set) var token = UUID()
    private(set) var cancelling = false
    var busy: Bool { phase != .idle }
    var canCancel: Bool { !cancelling && (phase == .importing || phase == .exporting) }

    mutating func begin(_ next: Phase) -> UUID? {
        guard !busy, next != .idle else { return nil }
        token = UUID()
        phase = next
        return token
    }

    mutating func cancel() {
        if canCancel { cancelling = true }
    }

    mutating func beginSaving(after export: UUID) -> Bool {
        guard token == export, phase == .exporting, !cancelling else { return false }
        phase = .saving
        return true
    }

    mutating func finish(_ id: UUID) {
        guard token == id else { return }
        phase = .idle
        cancelling = false
    }
}
