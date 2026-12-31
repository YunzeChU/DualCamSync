import SwiftUI

@Observable
final class FunctionPanelExpansion {
    var key: String?
    var showingPresets = false
    var applied = false
}

struct FunctionPanel: View {
    let controls: CaptureControlLayout
    let countingDown: Bool
    let onReframe: () -> Void
    let onDismiss: () -> Void
    let onResetPiP: () -> Void

    @Environment(CameraManager.self) private var camera
    @Environment(ShootingAssists.self) private var assists
    @State private var localExpansion = FunctionPanelExpansion()
    #if DEBUG && targetEnvironment(simulator)
    @Environment(FunctionPanelExpansion.self) private var previewExpansion: FunctionPanelExpansion?
    #endif

    private var expansion: FunctionPanelExpansion {
        #if DEBUG && targetEnvironment(simulator)
        if camera.isLensPreviewForTesting, let previewExpansion { return previewExpansion }
        #endif
        return localExpansion
    }
    private var locked: Bool {
        camera.orientationLocked || countingDown || !camera.captureAccessReady
    }

    var body: some View {
        ScrollViewReader { scroll in
            CapturePanel(title: "功能", onDismiss: onDismiss) {
                VStack(alignment: .leading, spacing: 8) {
                    if camera.orientationLocked {
                        Text(camera.isRecording ? "录制中，镜头和画质已锁定" : "录制正在准备或收尾，暂时无法切换")
                            .font(.caption.weight(.medium)).foregroundStyle(.yellow)
                    } else if let issue = camera.missingPermissionSummary {
                        Text(issue).font(.caption.weight(.medium)).foregroundStyle(.yellow)
                    }
                    captureOptions
                    ForEach(camera.visibleSlots) { slot in
                        cameraSection(slot)
                    }
                    if camera.layout == .pictureInPicture {
                        disclosure("pip", title: "画中画样式",
                                   value: camera.pipFraming.composition.appearance.form.title,
                                   disabled: !camera.canEditPiP || !camera.captureAccessReady)
                        if expansion.key == "pip" {
                            PiPAppearanceOptions(controls: controls, onReset: onResetPiP)
                        }
                    }
                    disclosure("assists", title: "拍摄辅助", value: assists.summary)
                    if expansion.key == "assists" { AssistOptions() }
                    menuRow(title: "拍摄预设", value: "", icon: "bookmark", disabled: locked) {
                        guard !locked else { return }
                        expansion.key = nil
                        expansion.applied = false
                        expansion.showingPresets = true
                    }
                    menuRow(title: "拍后合成", value: camera.isSavingVideos ? "正在保存" : "从相册选两段",
                            icon: "film.stack", disabled: camera.orientationLocked || countingDown ||
                            camera.isSavingVideos || camera.reframeCapture.suspended, action: onReframe)
                }
            }
            .onChange(of: expansion.key) { _, key in
                guard let key else { return }
                withAnimation(.snappy) { scroll.scrollTo(key, anchor: .top) }
            }
            #if DEBUG && targetEnvironment(simulator)
            .task {
                guard camera.isLensPreviewForTesting, let key = previewExpansion?.key else { return }
                // 复用真实展开项及滚动容器，等内容首次排版后定位到小节标题。
                await Task.yield()
                if !Task.isCancelled { scroll.scrollTo(key, anchor: .top) }
            }
            #endif
        }
        .sheet(isPresented: Binding(get: { expansion.showingPresets },
                                    set: { expansion.showingPresets = $0 }),
               onDismiss: { if expansion.applied { onDismiss() } }) {
            ShootingPresetSheet(camera: camera, countingDown: countingDown, controls: controls) {
                expansion.applied = true
            }
        }
    }

    private var captureOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading("成片方式")
            CaptureChoices(values: RecordingMode.allCases, selected: camera.mode,
                           label: { $0.displayName }, emphasis: true, enabled: { _ in !locked }) { mode in
                guard !locked else { return }
                expansion.key = nil
                camera.setMode(mode)
            }
            heading("画质 · 分辨率与每秒帧数")
            CaptureChoices(values: ResolutionPreset.allCases, selected: camera.preset,
                           label: { "\($0.displayName) \($0.fps)" },
                           enabled: { !locked && camera.presetAvailability[$0] == true }) { preset in
                guard !locked, camera.presetAvailability[preset] == true else { return }
                expansion.key = nil
                camera.setPreset(preset)
            }
            heading(camera.mode == .composite ? "成片布局" : "取景布局 · 不改变原片")
            CaptureChoices(values: PreviewLayout.allCases, selected: camera.layout,
                           label: { $0.displayName }, enabled: { _ in !locked }) { layout in
                guard !locked else { return }
                expansion.key = nil
                camera.setLayout(layout)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.88))
            .accessibilityAddTraits(.isHeader)
    }

    private func cameraSection(_ slot: CameraSlot) -> some View {
        let key = "cam-\(slot.id)"
        let current = slot == .a ? camera.cameraA : camera.cameraB
        let other = slot == .a ? camera.cameraB : camera.cameraA
        return VStack(spacing: 4) {
            disclosure(key, title: camera.lensLabel(for: slot), value: "", disabled: locked)
            if expansion.key == key && !locked {
                ForEach(camera.availableCameras) { option in
                    let usable = other.map {
                        $0.id != option.id && CameraPairProbe.shared.canUseTogether($0, option)
                    } ?? true
                    let selected = option.id == current?.id
                    Button {
                        guard !locked && usable && !selected else { return }
                        camera.selectCamera(option, for: slot)
                        onDismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: option.systemImage).frame(width: 22)
                            Text(option.fullName).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if selected { Image(systemName: "checkmark").foregroundStyle(.yellow) }
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(usable || selected ? 1 : 0.48)
                    .disabled(!usable || selected)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func disclosure(_ key: String, title: String, value: String, disabled: Bool = false) -> some View {
        menuRow(title: title, value: value, key: key, disabled: disabled) {
            withAnimation(.snappy) { expansion.key = expansion.key == key ? nil : key }
        }
        .id(key)
        .accessibilityHint(expansion.key == key ? "轻点收起" : "轻点展开")
    }

    private func menuRow(title: String, value: String, icon: String? = nil,
                         key: String? = nil, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).frame(width: 20) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(title).fixedSize()
                        Spacer(minLength: 0)
                        if !value.isEmpty { detail(value).fixedSize() }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                        if !value.isEmpty { detail(value) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: key == nil ? "chevron.right" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(key != nil && expansion.key == key ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .font(.subheadline.weight(.semibold))
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.68 : 1)
    }

    private func detail(_ value: String) -> some View {
        Text(value).font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.88))
    }
}
