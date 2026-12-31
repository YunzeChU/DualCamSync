import SwiftUI
import UIKit

/// 只有取景页挂载时观察它所在窗口的触点。代理在目标视图 touchesBegan 前收到通知，
/// 对每个触点都返回 false，因此识别器没有自己的触摸、不跟踪移动，也不会识别或拦截手势。
struct CaptureContactObserver: UIViewRepresentable {
    let history: ShutterContactHistory

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.history = history
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
        view.history = history
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.detach()
    }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        weak var history: ShutterContactHistory?
        private(set) lazy var observer: UITapGestureRecognizer = {
            let value = UITapGestureRecognizer(target: nil, action: nil)
            value.delegate = self
            value.cancelsTouchesInView = false
            value.delaysTouchesBegan = false
            value.delaysTouchesEnded = false
            value.requiresExclusiveTouchType = false
            value.allowedPressTypes = []
            return value
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard observer.view !== window else { return }
            detach()
            window?.addGestureRecognizer(observer)
        }

        func detach() {
            guard let window = observer.view else { return }
            history?.invalidate()
            window.removeGestureRecognizer(observer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            history?.invalidate()
            return false
        }
    }
}
