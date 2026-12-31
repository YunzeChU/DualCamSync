import CoreGraphics
import Foundation

/// 不同 UIView 各自收触摸，第二个手指可能落在小窗或另一半分屏，原视图不会收到 began。
/// 在同一画布共享输入代号，使旧的长按计时器、滑动和抬手都失效。
final class MeteringInput {
    private var current: UUID?

    func begin(touchCount: Int) -> UUID? {
        current = touchCount == 1 ? UUID() : nil
        return current
    }

    func beginPiP(localCount: Int, totalCount: Int) -> UUID? {
        current = (1...2).contains(localCount) && localCount == totalCount ? UUID() : nil
        return current
    }

    func cancel() { current = nil }
    func owns(_ token: UUID?) -> Bool { token != nil && current == token }
}

/// 对焦和测光能力分别判断。固定焦点镜头仍可单独测光。
enum LensMetering {
    enum Action: Equatable {
        case unchanged, followPoint, lockAfterAdjusting, lockCurrent, unlock
    }

    struct Capability {
        let point: Bool
        let continuous: Bool
        let single: Bool
        let lock: Bool

        func action(holding: Bool, release: Bool, locked: Bool) -> Action {
            if holding {
                guard lock, continuous else { return .unchanged }
                if release { return locked ? .unlock : .unchanged }
                return point && single ? .lockAfterAdjusting : .lockCurrent
            }
            // 轻点只调整未锁定的参数，不能破坏设置面板里单独指定的锁。
            return point && continuous && !locked ? .followPoint : .unchanged
        }
    }

    static func isDevicePoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && (0...1).contains(point.x) && (0...1).contains(point.y)
    }

    static func biasRange(minimum: Float, maximum: Float) -> ClosedRange<Float>? {
        guard minimum.isFinite, maximum.isFinite, minimum < maximum else { return nil }
        return minimum...maximum
    }

    /// 每 75 点约 1 EV，按 0.1 EV 量化以减少录像中设备配置锁的争用。
    static func bias(start: Float, displacement: CGFloat, range: ClosedRange<Float>) -> Float? {
        guard start.isFinite, displacement.isFinite else { return nil }
        let value = ((start - Float(displacement) / 75) * 10).rounded() / 10
        guard value.isFinite else { return nil }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    static func allowsDrag(from point: CGPoint, near anchor: CGPoint, translation: CGPoint) -> Bool {
        abs(point.x - anchor.x) <= 66 && abs(point.y - anchor.y) <= 58 &&
        abs(translation.y) > abs(translation.x)
    }

    static func feedbackFrame(at point: CGPoint, width: CGFloat, in bounds: CGRect) -> CGRect {
        let width = min(bounds.width, width)
        let height = min(bounds.height, 24)
        let x = min(max(bounds.minX, point.x - width / 2), bounds.maxX - width)
        let y = point.y - bounds.minY > 62 ? point.y - 58 : min(point.y + 34, bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
