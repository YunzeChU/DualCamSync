import AVFoundation
import SwiftUI
import UIKit

/// 只覆盖主画面或分屏中的单个镜头。小窗和控制条都排在它上面，预览层仍然纯显示。
struct PreviewMeteringSurface: UIViewRepresentable {
    let camera: CameraManager
    let slot: CameraSlot
    let input: MeteringInput
    let enabled: Bool
    let generation: Int
    let orientation: UIInterfaceOrientation
    let countingDown: Bool
    let recording: Bool
    let layout: PreviewLayout

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateUIView(_ view: Surface, context: Context) {
        if view.slot != slot || view.generation != generation || view.orientation != orientation ||
            view.countingDown != countingDown || view.recording != recording || view.previewLayout != layout ||
            view.isUserInteractionEnabled != enabled {
            view.reset()
        }
        view.camera = camera
        view.slot = slot
        view.input = input
        view.recording = recording
        view.countingDown = countingDown
        view.previewLayout = layout
        view.generation = generation
        view.orientation = orientation
        view.isUserInteractionEnabled = enabled
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.reset() }

    final class Surface: UIView {
        weak var camera: CameraManager?
        weak var input: MeteringInput?
        private var token: UUID?
        var slot: CameraSlot = .a
        var countingDown = false
        var recording = false
        var previewLayout: PreviewLayout = .pictureInPicture
        var generation = 0
        var orientation: UIInterfaceOrientation = .unknown
        private var origin: CGPoint?
        private var marker: CGPoint?
        private var biasAtStart: Float?
        private var hold: DispatchWorkItem?
        private var hide: DispatchWorkItem?
        private let square = UIView()
        private let label = UILabel()

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            isMultipleTouchEnabled = true
            square.layer.borderColor = UIColor.systemYellow.cgColor
            square.layer.borderWidth = 1.5
            square.layer.cornerRadius = 5
            square.layer.shadowColor = UIColor.black.cgColor
            square.layer.shadowOpacity = 0.45
            square.layer.shadowRadius = 2
            square.layer.shadowOffset = .zero
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            label.textColor = .systemYellow
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.72
            label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            label.layer.cornerRadius = 6
            label.clipsToBounds = true
            for view in [square, label] {
                view.isUserInteractionEnabled = false
                view.isHidden = true
                addSubview(view)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func reset() {
            cancelInput()
            hide?.cancel()
            hide = nil
            marker = nil
            square.isHidden = true
            label.isHidden = true
        }

        private func cancelInput() {
            hold?.cancel()
            hold = nil
            token = nil
            origin = nil
            biasAtStart = nil
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let id = input?.begin(touchCount: event?.allTouches?.count ?? 0), let touch = touches.first else {
                cancelInput()
                return
            }
            token = id
            let point = touch.location(in: self)
            origin = point
            let task = DispatchWorkItem { [weak self] in
                guard let self, self.input?.owns(id) == true, self.token == id,
                      self.origin != nil, self.window != nil else { return }
                self.cancelInput()
                self.measure(point, holding: true)
            }
            hold = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: task)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard input?.owns(token) == true, let start = origin, event?.allTouches?.count == 1, let touch = touches.first,
                  let camera, camera.canAdjustLensControls else { cancelInput(); return }
            let point = touch.location(in: self)
            let move = CGPoint(x: point.x - start.x, y: point.y - start.y)
            if biasAtStart == nil {
                guard hypot(move.x, move.y) >= 9 else { return }
                guard let marker, LensMetering.allowsDrag(from: start, near: marker, translation: move)
                else { cancelInput(); return }
                hold?.cancel()
                hold = nil
                biasAtStart = camera.exposureBias[slot.index]
            }
            guard let marker, let initial = biasAtStart, let range = camera.exposureBiasRange(for: slot),
                  let value = LensMetering.bias(start: initial, displacement: move.y, range: range),
                  value != camera.exposureBias[slot.index],
                  camera.setExposureBias(value, slot: slot) else { return }
            show(marker, message: String(format: "%+.1f EV", value))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            defer { cancelInput() }
            guard input?.owns(token) == true, let start = origin, biasAtStart == nil,
                  event?.allTouches?.count == 1, let end = touches.first?.location(in: self),
                  hypot(end.x - start.x, end.y - start.y) < 9 else { return }
            measure(end, holding: false)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelInput() }

        private func measure(_ point: CGPoint, holding: Bool) {
            guard let camera, camera.previewGeneration == generation, bounds.contains(point),
                  let preview = (slot == .a ? camera.previewLayerA : camera.previewLayerB),
                  preview.superlayer != nil, preview.connection?.isEnabled == true else { return }
            // AVCaptureVideoPreviewLayer 处理 aspect-fill 裁切、前置镜像和旋转。
            let local = preview.convert(point, from: layer)
            guard preview.bounds.contains(local) else { return }
            let target = preview.captureDevicePointConverted(fromLayerPoint: local)
            guard let message = camera.meter(at: target, slot: slot, holding: holding) else { return }
            show(point, message: message)
        }

        private func show(_ point: CGPoint, message: String) {
            hide?.cancel()
            marker = point
            square.frame = CGRect(x: point.x - 28, y: point.y - 28, width: 56, height: 56)
            square.isHidden = false
            let ev = camera?.exposureBiasRange(for: slot) != nil && !message.contains("EV")
            label.text = ev ? "\(message)  ↕ EV" : message
            label.frame = LensMetering.feedbackFrame(at: point, width: ceil(label.intrinsicContentSize.width) + 16,
                                                    in: bounds)
            label.isHidden = false
            let task = DispatchWorkItem { [weak self] in
                self?.marker = nil
                self?.square.isHidden = true
                self?.label.isHidden = true
            }
            hide = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: task)
        }
    }
}
