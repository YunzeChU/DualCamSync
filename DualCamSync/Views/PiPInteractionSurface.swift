import SwiftUI
import UIKit

/// A single UIKit touch owner for PiP. SwiftUI's independent tap/drag/magnify
/// recognizers can leave a one-finger drag active after a two-finger pinch;
/// this surface keeps one operation until every touch has left the window.
struct PiPInteractionSurface: UIViewRepresentable {
    var enabled: Bool
    var canvas: CGSize
    var framing: PiPFraming
    var input: MeteringInput
    var onTap: () -> Void
    var onChange: (PiPFraming) -> Void
    var onCommit: (PiPFraming) -> Void

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.isMultipleTouchEnabled = true
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        if !enabled || view.canvas != canvas {
            view.cancelInteraction(duringUpdate: true)
        }
        view.canvas = canvas
        view.framing = framing
        view.input = input
        view.onTap = onTap
        view.onChange = onChange
        view.onCommit = onCommit
        view.isUserInteractionEnabled = enabled
    }

    final class TouchView: UIView {
        var canvas = CGSize.zero
        var framing = PiPFraming()
        weak var input: MeteringInput?
        private var token: UUID?
        var onTap: () -> Void = {}
        var onChange: (PiPFraming) -> Void = { _ in }
        var onCommit: (PiPFraming) -> Void = { _ in }
        private var anchor = PiPFraming()
        private var points: [ObjectIdentifier: CGPoint] = [:]
        private var firstPoint: CGPoint?
        private var firstTime: TimeInterval = 0
        private var pinchDistance: CGFloat?
        private var frozenUntilLift = false
        private var ownership = PiPTouchOwnership()

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            guard super.point(inside: point, with: event) else { return false }
            let radius = framing.composition.cornerRadius(for: bounds.size)
            return radius == 0 || UIBezierPath(roundedRect: bounds, cornerRadius: radius).contains(point)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if points.isEmpty {
                token = input?.beginPiP(localCount: touches.count, totalCount: event?.allTouches?.count ?? 0)
                anchor = framing
                firstTime = touches.first?.timestamp ?? 0
            }
            for touch in touches { points[ObjectIdentifier(touch)] = touch.location(in: window) }
            if points.count == 1 { firstPoint = points.values.first }
            // 一个手指在主画面，另一个在小窗时，不把后者误判成交换手势。
            validateOwnership(in: event)
            updateOwnership()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            validateOwnership(in: event)
            for touch in touches where points[ObjectIdentifier(touch)] != nil {
                points[ObjectIdentifier(touch)] = touch.location(in: window)
            }
            updateOwnership()
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            validateOwnership(in: event)
            let tracked = touches.filter { points[ObjectIdentifier($0)] != nil }
            guard let last = tracked.first else { return }
            // A fast drag may deliver its only significant displacement at lift.
            for touch in tracked { points[ObjectIdentifier(touch)] = touch.location(in: window) }
            updateOwnership()
            let travel = translationMagnitude
            for touch in tracked { points.removeValue(forKey: ObjectIdentifier(touch)) }
            guard let finished = ownership.finishIfAllTouchesEnded(points.count) else {
                // Do not pair a replacement finger with the old pinch baseline.
                frozenUntilLift = true
                return
            }
            let isTap = !frozenUntilLift && finished == .pending &&
                PiPTouchOwnership.isTap(duration: last.timestamp - firstTime, travel: travel)
            if !frozenUntilLift && finished == .pan {
                let snapped = framing.snappedAfterPan(in: canvas)
                if framing != snapped {
                    framing = snapped
                    onChange(snapped)
                }
            }
            reset()
            if isTap { onTap() }
            else if finished != .pending { onCommit(framing) }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches { points.removeValue(forKey: ObjectIdentifier(touch)) }
            frozenUntilLift = true
            if points.isEmpty { cancelInteraction() }
        }

        func cancelInteraction(duringUpdate: Bool = false) {
            if ownership.operation != .pending {
                // 方向变化和面板展开可能正在执行 SwiftUI 更新，先退出本次布局再收尾。
                if duringUpdate {
                    DispatchQueue.main.async { [onCommit, framing] in onCommit(framing) }
                } else {
                    onCommit(framing)
                }
            }
            reset()
        }

        private func reset() {
            token = nil
            points.removeAll(); firstPoint = nil; pinchDistance = nil
            frozenUntilLift = false
            _ = ownership.finishIfAllTouchesEnded(0)
        }

        private func validateOwnership(in event: UIEvent?) {
            // 主画面上后按下的手指即使先抬起，也不能让小窗重新获得本次手势。
            if input?.owns(token) != true || points.count > 2 || (event?.allTouches?.count ?? 0) > points.count {
                frozenUntilLift = true
            }
        }

        private var translationMagnitude: CGFloat {
            guard let start = firstPoint, let point = points.values.first else { return 0 }
            return hypot(point.x - start.x, point.y - start.y)
        }

        private func updateOwnership() {
            guard !points.isEmpty, !frozenUntilLift, canvas.width > 0, canvas.height > 0 else { return }
            let travel = translationMagnitude
            let operation = ownership.update(touchCount: points.count, translationMagnitude: travel)
            var next = anchor
            switch operation {
            case .pending: return
            case .pan:
                guard let start = firstPoint, let point = points.values.first else { return }
                next.composition.center.x += (point.x - start.x) / canvas.width
                next.composition.center.y += (point.y - start.y) / canvas.height
            case .scale:
                let pair = Array(points.values.prefix(2))
                guard pair.count == 2 else { return }
                let distance = hypot(pair[1].x - pair[0].x, pair[1].y - pair[0].y)
                guard let baseline = pinchDistance else {
                    // Pinch around the currently visible center, even after a pan.
                    anchor = framing
                    pinchDistance = max(distance, 1)
                    return
                }
                next.composition.widthFraction *= distance / baseline
            }
            guard next.isValid else { return }
            let bounded = next.clamped(in: canvas)
            guard bounded != framing else { return }
            framing = bounded
            onChange(bounded)
        }
    }
}
