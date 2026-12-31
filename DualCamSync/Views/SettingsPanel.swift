import CoreLocation
import Observation
import SwiftUI
import UIKit

/// Editing a lens changes only that lens. Selecting a row never swaps cameras
/// or changes the recording configuration.
struct SettingsPanel: View {
    var countingDown = false
    let onDismiss: () -> Void
    @Environment(CameraManager.self) private var camera
    @Environment(\.dynamicTypeSize) private var typeSize
    @Observable final class Selection { var slot: CameraSlot? }
    @State private var selection = Selection()

    private var policy: CaptureSettingsPolicy {
        CaptureSettingsPolicy(accessReady: camera.captureAccessReady,
                              outputLocked: camera.orientationLocked || countingDown,
                              lensControlsReady: camera.canAdjustLensControls)
    }

    var body: some View {
        CapturePanel(title: "设置", onDismiss: onDismiss) {
            VStack(alignment: .leading, spacing: 14) {
                if let message = status {
                    Text(message)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.yellow)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if camera.captureAccessReady {
                    if camera.isRecording && !camera.isStarting {
                        lensControls
                        recordingOptions
                    } else {
                        recordingOptions
                        lensControls
                    }
                } else if camera.includeLocation {
                    // Permission denial must never prevent switching off location.
                    locationOption
                }
            }
            .tint(.yellow)
        }
    }

    private var status: String? {
        if !camera.captureAccessReady { return camera.missingPermissionSummary ?? "相机和麦克风尚未就绪" }
        if camera.isStarting { return "正在启动录制，设置已锁定" }
        if camera.isFinalizing { return "正在结束录制，设置已锁定" }
        if camera.isRecording { return "录制中可调对焦和曝光，其他设置已锁定" }
        if countingDown { return "倒计时中，画质、声音、地点和防抖已锁定" }
        return nil
    }

    private var recordingOptions: some View {
        VStack(alignment: .leading, spacing: 2) {
            option("10-bit HDR · HEVC",
                   active: camera.dolbyVisionEnabled,
                   editable: policy.outputEditable,
                   unavailable: camera.isDolbyVisionAvailable ? nil : "当前镜头或画质不支持",
                   set: camera.setDolbyVision)
            if camera.mode == .composite && camera.dolbyVisionEnabled &&
                camera.hdrPipelineVerified && !camera.hdrPipelineOK {
                note("未收到 10-bit 画面，请先关闭 HDR")
            }
            if policy.outputEditable && camera.dolbyVisionEnabled && !camera.isDolbyVisionAvailable {
                recoveryAction("关闭 HDR") { camera.setDolbyVision(false) }
            }
            option("空间音频",
                   active: camera.spatialAudioActive,
                   editable: policy.outputEditable,
                   unavailable: spatialAudioReason,
                   set: camera.setSpatialAudio)
            if camera.mode == .dualFiles && policy.outputEditable &&
                camera.spatialAudioEnabled && !camera.spatialAudioActive {
                recoveryAction("关闭空间音频") { camera.setSpatialAudio(false) }
            }
            locationOption
        }
    }

    private var spatialAudioReason: String? {
        guard camera.mode == .dualFiles else { return "仅“分别保存”可用" }
        guard camera.isSpatialAudioAvailable else { return "当前麦克风不支持" }
        if camera.spatialAudioEnabled != camera.spatialAudioActive { return "音频输入尚未就绪" }
        return nil
    }

    @ViewBuilder
    private var locationOption: some View {
        let authorization = camera.locationPolicy.authorization
        let denied = authorization == .denied || authorization == .restricted
        let canTurnOff = camera.includeLocation && !camera.orientationLocked && !countingDown
        option("在相册记录地点",
               active: camera.locationPolicy.canUseLocation,
               editable: policy.outputEditable || (canTurnOff && camera.locationPolicy.canUseLocation),
               unavailable: denied ? (authorization == .restricted ? "定位受系统限制" : "系统未授权定位") : nil,
               set: { enabled in
                   guard !enabled || policy.outputEditable else { return }
                   camera.setIncludeLocation(enabled)
               })
        if canTurnOff && !camera.locationPolicy.canUseLocation {
            recoveryAction("停用地点记录") { camera.setIncludeLocation(false) }
            note("停用后，即使恢复定位权限也不会记录地点。")
        }
        if authorization == .denied && !camera.orientationLocked && !countingDown,
           let url = URL(string: UIApplication.openSettingsURLString) {
            recoveryAction("打开系统设置") { UIApplication.shared.open(url) }
                .accessibilityHint("可前往系统设置检查定位权限")
        }
    }

    private var lensControls: some View {
        let slot = selection.slot ?? camera.visibleSlots.first ?? .a
        return VStack(alignment: .leading, spacing: 4) {
            Text("镜头控制")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))
                .accessibilityAddTraits(.isHeader)
            lensPicker(selected: slot)
            VStack(alignment: .leading, spacing: 2) {
                exposure(slot)
                option("锁定对焦", active: camera.focusLockState[slot.index],
                       editable: policy.lensEditable,
                       unavailable: camera.supportsFocusLock(slot) ? nil : "此镜头不支持",
                       role: camera.role(for: slot)) { camera.setFocusLock($0, slot: slot) }
                option("锁定曝光", active: camera.exposureLockState[slot.index],
                       editable: policy.lensEditable,
                       unavailable: camera.supportsExposureLock(slot) ? nil : "此镜头不支持",
                       role: camera.role(for: slot)) { camera.setExposureLock($0, slot: slot) }
                option("视频防抖", active: camera.stabilizationEnabled[slot.index],
                       editable: policy.outputEditable,
                       unavailable: camera.supportsStabilization(slot) ? nil : "当前镜头或画质不支持",
                       role: camera.role(for: slot)) { camera.setStabilization($0, slot: slot) }
            }
            .id(slot)
        }
    }

    private func lensPicker(selected: CameraSlot) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 6))
            : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            ForEach(camera.visibleSlots) { slot in
                let active = selected == slot
                Button {
                    selection.slot = slot
                } label: {
                    VStack(spacing: 2) {
                        Text(camera.role(for: slot))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(active ? Color.yellow : .white)
                        Text(camera.lensDisplayName(for: slot))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .captureChoiceBackground(active: active)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(camera.lensLabel(for: slot))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private func exposure(_ slot: CameraSlot) -> some View {
        if let range = camera.exposureBiasRange(for: slot) {
            let bias = camera.exposureBias[slot.index]
            let ev = CaptureSettingsPolicy.exposureLabel(bias)
            let role = camera.role(for: slot)
            let adjustment = policy.canResetExposure(value: bias, range: range)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(spacing: 8))
            VStack(spacing: 0) {
                layout {
                    Text("曝光补偿").frame(maxWidth: .infinity, alignment: .leading)
                    Text(ev).monospacedDigit().foregroundStyle(.yellow)
                    Button {
                        if policy.canResetExposure(value: camera.exposureBias[slot.index], range: range) {
                            camera.setExposureBias(0, slot: slot)
                        }
                    } label: {
                        Text("归零")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 10)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(!adjustment)
                    .accessibilityLabel("\(role)曝光补偿归零")
                }
                Slider(value: Binding(
                    get: { camera.exposureBias[slot.index] },
                    set: { if policy.lensEditable { camera.setExposureBias($0, slot: slot) } }
                ), in: range)
                .frame(minHeight: 44)
                .disabled(!policy.lensEditable)
                .accessibilityLabel("\(role)曝光补偿")
                .accessibilityValue(ev)
            }
        } else {
            statusRow("曝光补偿", value: "此镜头不支持")
        }
    }

    @ViewBuilder
    private func option(_ title: String, active: Bool, editable: Bool,
                        unavailable: String?, role: String = "",
                        set: @escaping (Bool) -> Void) -> some View {
        if let unavailable {
            statusRow(title, value: unavailable)
        } else if !editable {
            statusRow(title, value: active ? "开 · 已锁定" : "关 · 已锁定")
        } else {
            Toggle(title, isOn: Binding(get: { active }, set: { value in
                if value != active { set(value) }
            }))
            .frame(minHeight: 44)
            .accessibilityLabel(role + title)
        }
    }

    private func statusRow(_ title: String, value: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            note(value)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline)
            .foregroundStyle(.white.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func recoveryAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

struct CaptureSettingsPolicy {
    let accessReady: Bool
    let outputLocked: Bool
    let lensControlsReady: Bool

    var outputEditable: Bool { accessReady && !outputLocked && lensControlsReady }
    var lensEditable: Bool { accessReady && lensControlsReady }

    static func exposureLabel(_ value: Float) -> String {
        guard value.isFinite else { return "— EV" }
        if value == 0 { return "0.0 EV" }
        let sign = value > 0 ? "+" : "−"
        // The slider is continuous. Do not show a signed zero near its center.
        return sign + String(format: abs(value) < 0.05 ? "%.1g EV" : "%.1f EV", abs(value))
    }

    func canResetExposure(value: Float, range: ClosedRange<Float>) -> Bool {
        lensEditable && value.isFinite && value != 0 && range.contains(0)
    }
}
