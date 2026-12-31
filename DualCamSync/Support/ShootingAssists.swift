import Foundation
import Observation
import UIKit

enum ShutterDelay: Int, CaseIterable {
    case off = 0, three = 3, five = 5, ten = 10
    var title: String { self == .off ? "关闭" : "\(rawValue) 秒" }
}

/// 只持久化本机界面偏好。传感器数值、倒计时任务和每次临时收起的状态不落盘。
@Observable
final class ShootingAssists {
    private let defaults: UserDefaults?
    var grid: Bool { didSet { defaults?.set(grid, forKey: "assist.grid") } }
    var safeArea: Bool { didSet { defaults?.set(safeArea, forKey: "assist.safeArea") } }
    var level: Bool { didSet { defaults?.set(level, forKey: "assist.level") } }
    var compact: Bool { didSet { defaults?.set(compact, forKey: "assist.compact") } }
    var delay: ShutterDelay { didSet { defaults?.set(delay.rawValue, forKey: "assist.delay") } }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        grid = defaults?.bool(forKey: "assist.grid") ?? false
        safeArea = defaults?.bool(forKey: "assist.safeArea") ?? false
        level = defaults?.bool(forKey: "assist.level") ?? false
        compact = defaults?.bool(forKey: "assist.compact") ?? false
        delay = ShutterDelay(rawValue: defaults?.integer(forKey: "assist.delay") ?? 0) ?? .off
    }

    var summary: String {
        let count = [grid, safeArea, level, compact].filter { $0 }.count
        if delay != .off { return "倒计时 \(delay.title)" }
        return count > 0 ? "已启用 \(count) 项" : "关闭"
    }
}

/// 与小窗、对焦共用同一个手势代号。另一指进入任意取景区后，即使它先离开，
/// 本次快门按压仍会失效。只有全新的一次单指按下才能再次触发快门。
struct ShutterTouchSequence {
    private var token: UUID?

    mutating func begin(_ input: MeteringInput, touchCount: Int) -> Bool {
        token = input.begin(touchCount: touchCount)
        return token != nil
    }

    mutating func cancel(_ input: MeteringInput) {
        if input.owns(token) { input.cancel() }
        token = nil
    }

    mutating func finish(_ input: MeteringInput, touchCount: Int, inside: Bool) -> Bool {
        defer { cancel(input) }
        return inside && touchCount == 1 && input.owns(token)
    }
}

/// 倒计时只产生一次“请求开录”。过期或迟到的回调绝不转发到快门的停录逻辑。
struct ShutterCountdown {
    private(set) var requestID: UUID?
    private(set) var remaining = 0
    private var generation = 0
    private var deadline: TimeInterval = 0
    var active: Bool { requestID != nil }

    mutating func begin(_ delay: ShutterDelay, now: TimeInterval, generation: Int) {
        guard delay != .off, !active, now.isFinite else { return }
        requestID = UUID()
        remaining = delay.rawValue
        deadline = now + Double(remaining)
        self.generation = generation
    }

    mutating func cancel() {
        requestID = nil
        remaining = 0
    }

    mutating func shouldStart(id: UUID, now: TimeInterval, generation: Int, ready: Bool) -> Bool {
        guard id == requestID else { return false }
        // 拒绝应用挂起、恢复或会话重配后才送达的旧请求。
        guard ready, generation == self.generation, now.isFinite,
              now <= deadline + 1 else {
            cancel()
            return false
        }
        if now < deadline {
            remaining = min(remaining, Int(ceil(min(10, deadline - now))))
            return false
        }
        cancel()
        return true
    }
}

enum LevelReading: Equatable {
    case horizon(degrees: Double)
    case overhead(dx: Double, dy: Double)

    /// Core Motion 的 x、y 以设备正面为准。映射到当前界面右、下，
    /// 使用录制锁定的界面方向，避免手机转动时水平线突然跳变 90°。
    static func project(x: Double, y: Double, orientation: UIInterfaceOrientation) -> Self? {
        guard x.isFinite, y.isFinite else { return nil }
        let right: Double
        let down: Double
        switch orientation {
        case .portrait: right = x; down = -y
        case .portraitUpsideDown: right = -x; down = y
        case .landscapeLeft: right = y; down = x
        case .landscapeRight: right = -y; down = -x
        default: return nil
        }
        // 俯拍、仰拍时重力几乎垂直屏幕，不再使用噪声很大的方位角。
        if hypot(right, down) < 0.2 { return .overhead(dx: right, dy: down) }
        var degrees = atan2(-right, down) * 180 / .pi
        if degrees > 90 { degrees -= 180 }
        if degrees < -90 { degrees += 180 }
        return .horizon(degrees: degrees)
    }

    var aligned: Bool {
        switch self {
        case .horizon(let degrees): return abs(degrees) <= 1
        case .overhead(let x, let y): return hypot(x, y) <= sin(.pi / 180)
        }
    }
}
