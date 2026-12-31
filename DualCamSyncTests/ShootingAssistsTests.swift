import XCTest
import UIKit
#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
#endif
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

    func testShutterRejectsLeavingTheCircleEvenIfTheFingerReturns() {
        let bounds = CGRect(x: 0, y: 0, width: 84, height: 84)
        let edge = CGPoint(x: 82, y: 42)
        let outside = CGPoint(x: 85, y: 42)
        var path = ShutterTapPath()
        XCTAssertFalse(path.begin(at: CGPoint(x: 2, y: 2), in: bounds))
        XCTAssertFalse(path.finish(at: edge, in: bounds))
        XCTAssertTrue(path.begin(at: edge, in: bounds))
        // 只移动 3 pt 就已越出外圈，不能因为位移小或手指移回来而恢复为轻点。
        XCTAssertFalse(path.move(to: outside, in: bounds))
        XCTAssertFalse(path.move(to: edge, in: bounds))
        XCTAssertFalse(path.finish(at: edge, in: bounds))
        XCTAssertTrue(path.begin(at: edge, in: bounds))
        XCTAssertFalse(path.finish(at: outside, in: bounds))
        XCTAssertTrue(path.begin(at: edge, in: bounds))
        XCTAssertTrue(path.finish(at: edge, in: bounds))
    }

    func testShutterRejectsLongTravelInsideCircleIncludingFastSwipeWithoutMove() {
        let bounds = CGRect(x: 0, y: 0, width: 84, height: 84)
        let left = CGPoint(x: 8, y: 42)
        let right = CGPoint(x: 76, y: 42)
        var path = ShutterTapPath()
        XCTAssertTrue(path.begin(at: left, in: bounds))
        XCTAssertTrue(path.move(to: CGPoint(x: 18, y: 42), in: bounds))
        // 每两帧只移 10 pt，累计离起点已达 20 pt。
        XCTAssertFalse(path.move(to: CGPoint(x: 28, y: 42), in: bounds))
        XCTAssertFalse(path.finish(at: left, in: bounds))
        XCTAssertTrue(path.begin(at: left, in: bounds))
        XCTAssertFalse(path.finish(at: right, in: bounds))
        XCTAssertTrue(path.begin(at: right, in: bounds))
        XCTAssertFalse(path.move(to: left, in: bounds))
        XCTAssertFalse(path.finish(at: right, in: bounds))
    }

    func testShutterAllowsTapJitterAndResetsAfterCancellation() {
        let bounds = CGRect(x: 0, y: 0, width: 84, height: 84)
        let center = CGPoint(x: 42, y: 42)
        var path = ShutterTapPath()
        XCTAssertTrue(path.begin(at: center, in: bounds))
        path.cancel()
        XCTAssertFalse(path.finish(at: center, in: bounds))
        XCTAssertTrue(path.begin(at: center, in: bounds))
        XCTAssertTrue(path.move(to: CGPoint(x: 44, y: 39), in: bounds))
        XCTAssertTrue(path.finish(at: CGPoint(x: 40, y: 43), in: bounds))
        XCTAssertFalse(path.finish(at: center, in: bounds))
        XCTAssertEqual(ShutterTapPath.maximumTravel, 14)
        XCTAssertTrue(path.begin(at: center, in: bounds))
        XCTAssertTrue(path.finish(at: CGPoint(x: 56, y: 42), in: bounds))
        XCTAssertTrue(path.begin(at: center, in: bounds))
        XCTAssertFalse(path.finish(at: CGPoint(x: 56.1, y: 42), in: bounds))
        XCTAssertTrue(path.begin(at: center, in: bounds))
        XCTAssertFalse(path.finish(at: CGPoint(x: 52, y: 52), in: bounds))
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

#if DEBUG && targetEnvironment(simulator)
/// 挂载真实的快门和取景容器。预览层不连接摄像头，测试不会启动会话或写入相册。
final class CaptureSurfaceTests: XCTestCase {
    @MainActor
    private func withSurface<V: View>(_ content: V, size: CGSize,
                                      check: (UIView) throws -> Void) async throws {
        let bounds = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: content.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let window = captureTestWindow(bounds: bounds)
        let container = UIViewController()
        window.rootViewController = container
        container.addChild(host)
        let surface = try XCTUnwrap(host.view)
        surface.autoresizingMask = []
        surface.frame = bounds
        container.view.addSubview(surface)
        host.didMove(toParent: container)
        window.isHidden = false
        defer {
            window.isHidden = true
            host.willMove(toParent: nil)
            surface.removeFromSuperview()
            host.removeFromParent()
            window.rootViewController = nil
        }
        container.view.layoutIfNeeded()
        await Task.yield()
        surface.frame = bounds
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        try check(surface)
    }

    @MainActor
    private func descendants<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var result: [T] = []
        for child in root.subviews {
            if let match = child as? T { result.append(match) }
            result.append(contentsOf: descendants(type, in: child))
        }
        return result
    }

    @MainActor
    func testShutterHitCircleAndActivationDuringStartupRecordingAndFinalization() async throws {
        // 等待首帧期间录制已经开始，仍要能手动停止。录制前准备和收尾则禁止重复触发。
        let states: [(recording: Bool, starting: Bool, finishing: Bool, enabled: Bool)] = [
            (false, false, false, true), (false, true, false, false),
            (true, true, false, true), (true, false, false, true), (false, false, true, false)
        ]
        for state in states {
            var activations = 0
            let shutter = ShutterButton(input: MeteringInput(), history: ShutterContactHistory(),
                                        isRecording: state.recording, isFinalizing: state.finishing,
                                        isStarting: state.starting, canStart: !state.recording,
                                        delay: .off, countingDown: false) { activations += 1 }
            try await withSurface(shutter, size: CGSize(width: 120, height: 120)) { root in
                let button = try XCTUnwrap(descendants(UIButton.self, in: root).first)
                XCTAssertEqual(button.bounds.size, CGSize(width: 84, height: 84))
                XCTAssertEqual(button.isEnabled, state.enabled)
                for point in [CGPoint(x: 1, y: 42), CGPoint(x: 83, y: 42),
                              CGPoint(x: 42, y: 1), CGPoint(x: 42, y: 83)] {
                    XCTAssertTrue(button.point(inside: point, with: nil))
                }
                XCTAssertFalse(button.point(inside: CGPoint(x: 1, y: 1), with: nil))
                XCTAssertEqual(button.accessibilityActivate(), state.enabled)
                XCTAssertEqual(activations, state.enabled ? 1 : 0)
            }
        }
    }

    @MainActor
    func testMeteringAndShutterStayAlignedWithTheActualPortraitAndLandscapePreview() async throws {
        let screens: [(CGSize, UIEdgeInsets)] = [
            (CGSize(width: 320, height: 568), .zero),
            (CGSize(width: 874, height: 402), UIEdgeInsets(top: 20, left: 62, bottom: 20, right: 62)),
            (CGSize(width: 440, height: 956), UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)),
            (CGSize(width: 852, height: 393), UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 0))
        ]
        for (size, insets) in screens {
            for recording in [false, true] {
                try await verifySurface(size: size, insets: insets, recording: recording, split: false)
            }
            try await verifySurface(size: size, insets: insets, recording: false, split: true)
        }
    }

    @MainActor
    private func verifySurface(size: CGSize, insets: UIEdgeInsets, recording: Bool, split: Bool) async throws {
        let controls = CaptureControlLayout(size: size, insets: insets)
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        camera.mode = .composite
        camera.layout = split ? .split : .pictureInPicture
        camera.interfaceOrientation = controls.landscape ? .landscapeLeft : .portrait
        camera.isRecording = recording
        let ui = CameraUIState(assists: ShootingAssists(defaults: nil))
        let a = AVCaptureVideoPreviewLayer(sessionWithNoConnection: camera.session)
        let b = AVCaptureVideoPreviewLayer(sessionWithNoConnection: camera.session)
        let screen = CameraView(previewing: camera, ui: ui, insets: insets) { slot in
            let preview = PreviewLayerView(layer: slot == .a ? a : b, onMount: {})
            let meter = PreviewMeteringSurface(camera: camera, slot: slot, input: ui.meteringInput,
                enabled: true, generation: camera.previewGeneration, orientation: camera.interfaceOrientation,
                countingDown: false, recording: recording, layout: camera.layout)
            return AnyView(preview.overlay {
                if split || slot == camera.pipFraming.primarySlot { meter }
            })
        }
        try await withSurface(screen, size: size) { root in
            let label = recording ? "停止录制" : "开始录制"
            let button = try XCTUnwrap(descendants(UIButton.self, in: root).first { $0.accessibilityLabel == label })
            let target = button.convert(button.bounds, to: root)
            XCTAssertEqual(target.midX, controls.shutter.x, accuracy: 0.6)
            XCTAssertEqual(target.midY, controls.shutter.y, accuracy: 0.6)
            XCTAssertTrue(controls.canvas.contains(target))
            let meters = descendants(PreviewMeteringSurface.Surface.self, in: root)
            XCTAssertEqual(meters.count, split ? 2 : 1)
            for meter in meters {
                let preview = meter.slot == .a ? a : b
                var frame = controls.canvas
                if split {
                    let axis: CGRectEdge = controls.landscape ? .minXEdge : .minYEdge
                    let half = (controls.landscape ? frame.width : frame.height) / 2
                    let parts = frame.divided(atDistance: half, from: axis)
                    frame = meter.slot == .a ? parts.slice : parts.remainder
                }
                verifyMeter(meter, preview: preview, in: root, frame: frame, bar: controls.controlsFrame)
            }
            if !split {
                // 模拟画面禁用真实触摸，直接调用小窗手势的轻点回调，检查实际构图和录制状态。
                let pip = try XCTUnwrap(descendants(PiPInteractionSurface.TouchView.self, in: root).first)
                let initial = camera.pipFraming
                pip.onTap()
                XCTAssertEqual(camera.pipFraming.primarySlot, .b)
                XCTAssertEqual(camera.pipFraming.composition, initial.composition)
                pip.onTap()
                XCTAssertEqual(camera.pipFraming, initial)
            }
            XCTAssertEqual(camera.isRecording, recording)
            XCTAssertFalse(camera.session.isRunning)
        }
    }

    @MainActor
    private func verifyMeter(_ meter: PreviewMeteringSurface.Surface, preview: AVCaptureVideoPreviewLayer,
                             in root: UIView, frame: CGRect, bar: CGRect) {
        let stripPoint = CGPoint(x: bar.midX, y: bar.midY)
        XCTAssertFalse(meter.point(inside: meter.convert(stripPoint, from: root), with: nil))
        let meterFrame = meter.convert(meter.bounds, to: root)
        XCTAssertEqual(meterFrame.minX, frame.minX, accuracy: 0.6)
        XCTAssertEqual(meterFrame.minY, frame.minY, accuracy: 0.6)
        XCTAssertEqual(meterFrame.maxX, frame.maxX, accuracy: 0.6)
        XCTAssertEqual(meterFrame.maxY, frame.maxY, accuracy: 0.6)
        XCTAssertNotNil(preview.superlayer)
        XCTAssertEqual(preview.videoGravity, .resizeAspectFill)
        let points = [CGPoint(x: frame.minX + 2, y: frame.minY + 2),
                      CGPoint(x: frame.midX, y: frame.midY),
                      CGPoint(x: frame.maxX - 2, y: frame.maxY - 2)]
        for screenPoint in points {
            let local = meter.convert(screenPoint, from: root)
            XCTAssertTrue(meter.point(inside: local, with: nil))
            let layerPoint = preview.convert(local, from: meter.layer)
            XCTAssertEqual(layerPoint.x, screenPoint.x - frame.minX, accuracy: 0.6)
            XCTAssertEqual(layerPoint.y, screenPoint.y - frame.minY, accuracy: 0.6)
        }
    }
}
#endif
