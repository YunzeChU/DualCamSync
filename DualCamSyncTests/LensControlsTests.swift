import UIKit
import XCTest
@testable import DualCamSync

final class LensControlsTests: XCTestCase {
    func testFeedbackLabelStaysWithinSplitOrPortraitPreviewAtAllEdges() {
        for bounds in [CGRect(x: 0, y: 0, width: 360, height: 640),
                       CGRect(x: 0, y: 0, width: 160, height: 93)] {
            for x in [bounds.minX, bounds.midX, bounds.maxX] {
                for y in [bounds.minY, bounds.midY, bounds.maxY] {
                    let frame = LensMetering.feedbackFrame(at: CGPoint(x: x, y: y), width: 181, in: bounds)
                    XCTAssertTrue(bounds.contains(frame))
                }
            }
        }
    }

    func testSecondTouchInDifferentPreviewInvalidatesOlderLongPressAndDrag() {
        let input = MeteringInput()
        let first = input.begin(touchCount: 1)
        XCTAssertTrue(input.owns(first))
        input.cancel() // 第二根手指落入画中画
        XCTAssertFalse(input.owns(first))
        let next = input.begin(touchCount: 1)
        XCTAssertFalse(input.owns(first))
        XCTAssertTrue(input.owns(next))
        XCTAssertNil(input.begin(touchCount: 2)) // 第二根手指落在另一半分屏
        XCTAssertFalse(input.owns(next))
        XCTAssertFalse(input.owns(nil))
    }

    func testOnlyPinchesStartingInsidePiPAreAllowedAndExternalTouchCancelsTapInBothOrders() {
        let input = MeteringInput()
        let main = input.begin(touchCount: 1)
        XCTAssertNil(input.beginPiP(localCount: 1, totalCount: 2))
        XCTAssertFalse(input.owns(main))
        let pip = input.beginPiP(localCount: 1, totalCount: 1)
        XCTAssertTrue(input.owns(pip))
        XCTAssertNil(input.begin(touchCount: 2))
        XCTAssertFalse(input.owns(pip))
        let pinch = input.beginPiP(localCount: 2, totalCount: 2)
        XCTAssertTrue(input.owns(pinch))
        XCTAssertNil(input.beginPiP(localCount: 3, totalCount: 3))
        XCTAssertFalse(input.owns(pinch))
    }

    func testReplacingOneCameraKeepsTheOtherControlStateAndRecordingPreferences() {
        for changed in CameraSlot.allCases {
            let camera = CameraManager()
            camera.focusLockState = [true, true]
            camera.exposureLockState = [true, true]
            camera.exposureBias = [1.2, -0.7]
            camera.stabilizationEnabled = [false, true]
            camera.resetLensControls(for: changed)
            XCTAssertEqual(camera.focusLockState, changed == .a ? [false, true] : [true, false])
            XCTAssertEqual(camera.exposureLockState, camera.focusLockState)
            XCTAssertEqual(camera.exposureBias, changed == .a ? [0, -0.7] : [1.2, 0])
            XCTAssertEqual(camera.stabilizationEnabled, [false, true])
        }
    }

    func testPiPAndSplitRolesTrackPresentationWithoutExchangingPhysicalControls() {
        let camera = CameraManager()
        camera.layout = .pictureInPicture
        camera.exposureBias = [1, -1]
        camera.setPiPFraming(PiPFraming(primarySlot: .b), in: CGSize(width: 360, height: 640))
        XCTAssertEqual(camera.visibleSlots, [.b, .a])
        XCTAssertEqual(camera.role(for: .a), "小窗")
        XCTAssertEqual(camera.role(for: .b), "主画面")
        camera.layout = .split
        XCTAssertEqual(camera.visibleSlots, [.a, .b])
        XCTAssertEqual(camera.role(for: .a), "上方")
        XCTAssertEqual(camera.role(for: .b), "下方")
        camera.interfaceOrientation = .landscapeLeft
        XCTAssertEqual(camera.role(for: .a), "左侧")
        XCTAssertEqual(camera.role(for: .b), "右侧")
        XCTAssertEqual(camera.exposureBias, [1, -1])
    }

    func testInTakeAdjustmentDoesNotAllowConfigurationChangesOrStopCapture() {
        let camera = CameraManager()
        camera.isStarting = true
        XCTAssertTrue(camera.orientationLocked)
        XCTAssertFalse(camera.canAdjustLensControls)
        camera.isRecording = true
        camera.isStarting = false
        XCTAssertTrue(camera.orientationLocked)
        XCTAssertTrue(camera.canAdjustLensControls)
        XCTAssertNil(camera.meter(at: .zero, slot: .a, holding: false))
        XCTAssertFalse(camera.setExposureBias(0.5, slot: .a))
        XCTAssertTrue(camera.isRecording)
        XCTAssertEqual(camera.previewGeneration, 0)
        camera.isRecording = false
        camera.isFinalizing = true
        XCTAssertTrue(camera.orientationLocked)
        XCTAssertFalse(camera.canAdjustLensControls)
    }

    func testIndependentFocusAndMeteringRespectCapabilitiesAndLocks() {
        let full = LensMetering.Capability(point: true, continuous: true, single: true, lock: true)
        let fixed = LensMetering.Capability(point: false, continuous: false, single: false, lock: true)
        let noPoint = LensMetering.Capability(point: false, continuous: true, single: true, lock: true)
        let noLock = LensMetering.Capability(point: true, continuous: true, single: false, lock: false)
        XCTAssertEqual(full.action(holding: false, release: false, locked: false), .followPoint)
        XCTAssertEqual(full.action(holding: false, release: true, locked: true), .unchanged)
        XCTAssertEqual(full.action(holding: true, release: false, locked: false), .lockAfterAdjusting)
        XCTAssertEqual(full.action(holding: true, release: true, locked: true), .unlock)
        XCTAssertEqual(full.action(holding: true, release: true, locked: false), .unchanged)
        XCTAssertEqual(fixed.action(holding: true, release: false, locked: false), .unchanged)
        XCTAssertEqual(noPoint.action(holding: true, release: false, locked: false), .lockCurrent)
        XCTAssertEqual(noLock.action(holding: true, release: false, locked: false), .unchanged)
    }

    func testInvalidDevicePointsAndBiasRangesNeverReachHardware() {
        XCTAssertTrue(LensMetering.isDevicePoint(.zero))
        XCTAssertTrue(LensMetering.isDevicePoint(CGPoint(x: 1, y: 1)))
        XCTAssertFalse(LensMetering.isDevicePoint(CGPoint(x: CGFloat.nan, y: 0)))
        XCTAssertFalse(LensMetering.isDevicePoint(CGPoint(x: -0.01, y: 0)))
        XCTAssertFalse(LensMetering.isDevicePoint(CGPoint(x: 0, y: 1.01)))
        XCTAssertNil(LensMetering.biasRange(minimum: -.infinity, maximum: 2))
        XCTAssertNil(LensMetering.biasRange(minimum: 0, maximum: 0))
        XCTAssertNil(LensMetering.biasRange(minimum: 1, maximum: -1))
        XCTAssertNil(LensMetering.biasRange(minimum: -1, maximum: .nan))
    }

    func testExposureDragIsLocalVerticalAndClamped() {
        let point = CGPoint(x: 145, y: 120)
        let anchor = CGPoint(x: 100, y: 100)
        let vertical = CGPoint(x: -2, y: 19)
        XCTAssertTrue(LensMetering.allowsDrag(from: point, near: anchor, translation: vertical))
        XCTAssertFalse(LensMetering.allowsDrag(from: point, near: .zero, translation: vertical))
        XCTAssertFalse(LensMetering.allowsDrag(from: point, near: anchor, translation: CGPoint(x: 60, y: 4)))
        XCTAssertEqual(LensMetering.bias(start: 0, displacement: -75, range: -3...3), 1)
        XCTAssertEqual(LensMetering.bias(start: -1, displacement: 600, range: -3...3), -3)
        XCTAssertEqual(LensMetering.bias(start: 1, displacement: -100, range: -2...2), 2)
        XCTAssertNil(LensMetering.bias(start: .nan, displacement: 1, range: -2...2))
    }
}
