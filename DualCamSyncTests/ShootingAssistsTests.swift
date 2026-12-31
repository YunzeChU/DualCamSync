import XCTest
import UIKit
@testable import DualCamSync

extension XCTestCase {
    /// 有宿主时优先使用前台场景。无宿主的 XCTest 进程没有可传入的 UIWindowScene，
    /// 仍需真实 UIWindow 让触摸观察器和 SwiftUI 宿主完成挂载。
    @MainActor
    func captureTestWindow(bounds: CGRect) -> UIWindow {
        let application: UIApplication? = UIApplication.shared
        let scenes = application?.connectedScenes.compactMap { $0 as? UIWindowScene } ?? []
        if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            let window = UIWindow(windowScene: scene)
            window.frame = bounds
            return window
        }
        return UIWindow(frame: bounds)
    }
}

final class ShootingAssistsTests: XCTestCase {
    func testShutterCannotFireWhenSecondFingerTouchesBlackBarOrSettingsThenLiftsFirst() {
        let history = ShutterContactHistory()
        let input = MeteringInput()
        var shutter = ShutterTouchSequence(history: history)
        for extraContacts in 1...3 {
            history.invalidate() // 快门第一指，先由窗口观察，再送到按钮。
            XCTAssertTrue(shutter.begin(input, touchCount: 1))
            for _ in 0..<extraContacts { history.invalidate() }
            // 无 touchesMoved，无取景区手势，第二指已抬起，结束事件只剩快门上的一指。
            XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
            history.invalidate()
            XCTAssertTrue(shutter.begin(input, touchCount: 1))
            XCTAssertTrue(shutter.finish(input, touchCount: 1, inside: true))
        }
        let pip = input.beginPiP(localCount: 1, totalCount: 1)
        history.invalidate()
        XCTAssertTrue(input.owns(pip), "被动观察器不能取消原有画中画缩放")
    }

    @MainActor
    func testPassiveContactObserverDetachesWithoutChangingTheWindow() async {
        let anchor = CaptureContactObserver.Anchor()
        let history = ShutterContactHistory()
        anchor.history = history
        let window = captureTestWindow(bounds: CGRect(x: 0, y: 0, width: 375, height: 667))
        let originallyMultiTouch = window.isMultipleTouchEnabled
        window.addSubview(anchor)
        XCTAssertTrue(anchor.observer.view === window)
        XCTAssertFalse(anchor.observer.cancelsTouchesInView)
        XCTAssertFalse(anchor.observer.delaysTouchesBegan)
        XCTAssertFalse(anchor.observer.delaysTouchesEnded)
        XCTAssertEqual(window.isMultipleTouchEnabled, originallyMultiTouch)
        let previous = history.revision
        anchor.removeFromSuperview()
        XCTAssertNil(anchor.observer.view)
        XCTAssertNotEqual(history.revision, previous)
    }

    func testTouchFromASecondFingerCannotFireAfterTheFirstFingerLifts() {
        let input = MeteringInput()
        var shutter = ShutterTouchSequence()
        let pip = input.beginPiP(localCount: 1, totalCount: 1)
        XCTAssertFalse(shutter.begin(input, touchCount: 2))
        XCTAssertFalse(input.owns(pip))
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
        let exposure = input.begin(touchCount: 1)
        XCTAssertFalse(shutter.begin(input, touchCount: 2))
        XCTAssertFalse(input.owns(exposure))
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
        _ = input.beginPiP(localCount: 2, totalCount: 2)
        XCTAssertFalse(shutter.begin(input, touchCount: 3))
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
    }

    func testShutterHeldFirstIsInvalidatedEvenWhenTheOtherTouchEndsFirst() {
        let input = MeteringInput()
        var shutter = ShutterTouchSequence()
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        _ = input.beginPiP(localCount: 1, totalCount: 2)
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        _ = input.begin(touchCount: 2)
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        XCTAssertTrue(shutter.finish(input, touchCount: 1, inside: true))
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
    }

    func testShutterRejectsOutsideCancelledAndMissingTouchEvents() {
        let input = MeteringInput()
        var shutter = ShutterTouchSequence()
        XCTAssertFalse(shutter.begin(input, touchCount: 0))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: false))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        shutter.cancel(input)
        XCTAssertFalse(shutter.finish(input, touchCount: 1, inside: true))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        XCTAssertFalse(shutter.finish(input, touchCount: 2, inside: true))
        XCTAssertTrue(shutter.begin(input, touchCount: 1))
        let other = input.begin(touchCount: 1)
        shutter.cancel(input)
        XCTAssertTrue(input.owns(other))
    }

    func testDisabledByDefaultAndPersistsOnlyChosenAssists() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let options = ShootingAssists(defaults: defaults)
        XCTAssertFalse(options.grid || options.safeArea || options.level || options.compact)
        XCTAssertEqual(options.delay, .off)
        options.grid = true
        options.safeArea = true
        options.compact = true
        options.delay = .five
        let restored = ShootingAssists(defaults: defaults)
        XCTAssertTrue(restored.grid && restored.safeArea && restored.compact)
        XCTAssertFalse(restored.level)
        XCTAssertEqual(restored.delay, .five)
        defaults.set(600, forKey: "assist.delay")
        XCTAssertEqual(ShootingAssists(defaults: defaults).delay, .off)
    }

    func testCountdownCompletesOnceAndNeverStartsEarly() throws {
        var state = ShutterCountdown()
        state.begin(.off, now: 10, generation: 1)
        XCTAssertFalse(state.active)
        for delay in [ShutterDelay.three, .five, .ten] {
            state.begin(delay, now: 10, generation: 1)
            let request = try XCTUnwrap(state.requestID)
            let end = 10 + Double(delay.rawValue)
            XCTAssertEqual(state.remaining, delay.rawValue)
            XCTAssertFalse(state.shouldStart(id: request, now: end - 0.02, generation: 1, ready: true))
            XCTAssertEqual(state.remaining, 1)
            XCTAssertTrue(state.shouldStart(id: request, now: end, generation: 1, ready: true))
            XCTAssertFalse(state.shouldStart(id: request, now: end, generation: 1, ready: true))
            XCTAssertFalse(state.active)
        }
    }

    func testCountdownCannotOutliveCancellationASessionChangeOrInterruption() throws {
        var state = ShutterCountdown()
        state.begin(.three, now: 0, generation: 4)
        let old = try XCTUnwrap(state.requestID)
        state.cancel()
        state.begin(.five, now: 1, generation: 4)
        let new = try XCTUnwrap(state.requestID)
        XCTAssertFalse(state.shouldStart(id: old, now: 3, generation: 4, ready: true))
        XCTAssertEqual(state.requestID, new)
        XCTAssertFalse(state.shouldStart(id: new, now: 6, generation: 5, ready: true))
        XCTAssertFalse(state.active)
        state.begin(.three, now: 6, generation: 5)
        let interrupted = try XCTUnwrap(state.requestID)
        XCTAssertFalse(state.shouldStart(id: interrupted, now: 7, generation: 5, ready: false))
        XCTAssertFalse(state.shouldStart(id: interrupted, now: 9, generation: 5, ready: true))
        state.begin(.ten, now: 10, generation: 5)
        let stale = try XCTUnwrap(state.requestID)
        XCTAssertFalse(state.shouldStart(id: stale, now: 22, generation: 5, ready: true))
        XCTAssertFalse(state.active)
    }

    func testLevelTracksLockedInterfaceInBothLandscapesAndPortrait() throws {
        for (orientation, x, y) in [(UIInterfaceOrientation.portrait, 0.0, -1.0),
                                   (.landscapeLeft, 1, 0), (.landscapeRight, -1, 0),
                                   (.portraitUpsideDown, 0, 1)] {
            let value = try XCTUnwrap(LevelReading.project(x: x, y: y, orientation: orientation))
            XCTAssertTrue(value.aligned)
            XCTAssertEqual(value, .horizon(degrees: 0))
        }
        let a = LevelReading.project(x: 0.5, y: -sqrt(0.75), orientation: .portrait)
        let b = LevelReading.project(x: sqrt(0.75), y: 0.5, orientation: .landscapeLeft)
        let c = LevelReading.project(x: -sqrt(0.75), y: -0.5, orientation: .landscapeRight)
        for value in [a, b, c] {
            guard case .horizon(let degrees)? = value else { return XCTFail("Expected horizon") }
            XCTAssertEqual(degrees, -30, accuracy: 0.001)
        }
    }

    func testLevelIndicatesOverheadAndRejectsInvalidData() {
        XCTAssertEqual(LevelReading.project(x: 0, y: 0, orientation: .portrait),
                       .overhead(dx: 0, dy: 0))
        XCTAssertTrue(LevelReading.overhead(dx: 0.01, dy: -0.01).aligned)
        XCTAssertFalse(LevelReading.overhead(dx: 0.03, dy: 0).aligned)
        XCTAssertNil(LevelReading.project(x: .infinity, y: 0, orientation: .portrait))
        XCTAssertNil(LevelReading.project(x: 0, y: 1, orientation: .unknown))
    }
}
