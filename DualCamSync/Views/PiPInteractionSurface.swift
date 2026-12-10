import SwiftUI
import UIKit

/// A single UIKit touch owner for PiP. SwiftUI's independent tap/drag/magnify
/// recognizers can leave a one-finger drag active after a two-finger pinch;
/// this surface keeps one operation until every touch has left the window.
struct PiPInteractionSurface: UIViewRepresentable {
    var enabled: Bool
    var onTap: () -> Void
    var onPanChanged: (CGSize) -> Void
    var onPanEnded: (CGSize) -> Void
    var onScaleChanged: (CGFloat) -> Void
    var onScaleEnded: () -> Void
    var onCancelled: () -> Void

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.callbacks = callbacks
        view.isMultipleTouchEnabled = true
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.isUserInteractionEnabled = enabled
        view.callbacks = callbacks
        if !enabled { view.cancelInteraction(notify: true) }
    }

    private var callbacks: TouchView.Callbacks {
        .init(onTap: onTap, onPanChanged: onPanChanged, onPanEnded: onPanEnded,
              onScaleChanged: onScaleChanged, onScaleEnded: onScaleEnded,
              onCancelled: onCancelled)
    }

    final class TouchView: UIView {
        struct Callbacks {
            var onTap: () -> Void
            var onPanChanged: (CGSize) -> Void
            var onPanEnded: (CGSize) -> Void
            var onScaleChanged: (CGFloat) -> Void
            var onScaleEnded: () -> Void
            var onCancelled: () -> Void
        }

        var callbacks = Callbacks(onTap: {}, onPanChanged: { _ in }, onPanEnded: { _ in },
                                  onScaleChanged: { _ in }, onScaleEnded: {}, onCancelled: {})
        private var points: [ObjectIdentifier: CGPoint] = [:]
        private var firstPoint: CGPoint?
        private var pinchDistance: CGFloat?
        private var latestTranslation = CGSize.zero
        private var ownership = PiPTouchOwnership()

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches { points[ObjectIdentifier(touch)] = touch.location(in: window) }
            if points.count == 1 { firstPoint = points.values.first }
            updateOwnership()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches { points[ObjectIdentifier(touch)] = touch.location(in: window) }
            updateOwnership()
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches { points.removeValue(forKey: ObjectIdentifier(touch)) }
            finishIfNeeded()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches { points.removeValue(forKey: ObjectIdentifier(touch)) }
            // Cancellation is not a completed gesture: it must never exchange
            // slots or commit a partial drag. A remaining finger keeps its
            // existing scale ownership until it leaves.
            if points.isEmpty { cancelInteraction(notify: true) }
        }

        func cancelInteraction(notify: Bool = false) {
            let hadInteraction = !points.isEmpty || ownership.operation != .pending
            let wasScale = ownership.operation == .scale
            points.removeAll(); firstPoint = nil; pinchDistance = nil; latestTranslation = .zero
            _ = ownership.finishIfAllTouchesEnded(0)
            guard notify, hadInteraction else { return }
            // updateUIView may be the caller. Defer all SwiftUI state writes.
            DispatchQueue.main.async { [callbacks] in
                if wasScale { callbacks.onScaleEnded() }
                callbacks.onCancelled()
            }
        }

        private func updateOwnership() {
            let translation = firstPoint.flatMap { start in points.values.first.map { hypot($0.x - start.x, $0.y - start.y) } } ?? 0
            let operation = ownership.update(touchCount: points.count, translationMagnitude: translation)
            switch operation {
            case .pending: break
            case .pan:
                guard let start = firstPoint, let point = points.values.first else { return }
                latestTranslation = CGSize(width: point.x - start.x, height: point.y - start.y)
                callbacks.onPanChanged(latestTranslation)
            case .scale:
                let pair = Array(points.values.prefix(2))
                guard pair.count == 2 else { return }
                let distance = hypot(pair[1].x - pair[0].x, pair[1].y - pair[0].y)
                let baseline = pinchDistance ?? max(distance, 0.001)
                pinchDistance = baseline
                callbacks.onScaleChanged(distance / baseline)
            }
        }

        private func finishIfNeeded() {
            guard let finished = ownership.finishIfAllTouchesEnded(points.count) else { return }
            switch finished {
            case .pending: callbacks.onTap()
            case .pan: callbacks.onPanEnded(latestTranslation)
            case .scale: callbacks.onScaleEnded()
            }
            firstPoint = nil; pinchDistance = nil; latestTranslation = .zero
        }
    }
}
