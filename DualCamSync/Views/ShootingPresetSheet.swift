import SwiftUI

struct ShootingPresetSheet: View {
    let camera: CameraManager
    let countingDown: Bool
    let controls: CaptureControlLayout?
    let onApplied: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store: ShootingPresetStore
    @State private var name = ""
    @State private var editing: ShootingPreset?
    @State private var deleting: ShootingPreset?
    @State private var issue: String?

    init(camera: CameraManager, countingDown: Bool, controls: CaptureControlLayout? = nil,
         store: ShootingPresetStore = ShootingPresetStore(),
         onApplied: @escaping () -> Void) {
        self.camera = camera
        self.countingDown = countingDown
        self.controls = controls
        self.onApplied = onApplied
        _store = State(initialValue: store)
    }

    private var busy: Bool { !camera.captureAccessReady || camera.orientationLocked || countingDown }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    if store.hasUnreadableData {
                        Text("部分预设数据无法读取，原始数据已保留。").foregroundStyle(.orange)
                    }
                    saveSection.id("save")
                    Section("我的预设") {
                        if store.presets.isEmpty {
                            Text("给当前配置命名并保存，下次点选即可使用。").foregroundStyle(.secondary)
                        }
                        ForEach(store.presets) { item in
                            presetRow(item)
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: editing?.id) { _, newValue in
                    if newValue != nil { withAnimation { scroll.scrollTo("save", anchor: .top) } }
                }
            }
            .navigationTitle("拍摄预设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .alert("预设提示", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(issue ?? "") }
            .confirmationDialog("删除「\(deleting?.name ?? "")」？", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible, presenting: deleting) { item in
                Button("删除预设", role: .destructive) {
                    do { try store.delete(id: item.id) }
                    catch { issue = error.localizedDescription }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var saveSection: some View {
        Section {
            if let value = editing?.configuration ?? camera.shootingConfiguration {
                description(value)
                TextField("如「旅行双机位」", text: $name)
                    .submitLabel(.done)
                    .onSubmit { if !busy && !store.blocked { save(value) } }
                HStack {
                    Button(editing == nil ? "保存当前配置" : "确认重命名") {
                        save(value)
                    }
                    .disabled(busy || store.blocked || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if editing != nil {
                        Spacer()
                        Button("取消重命名", action: clearName)
                    }
                }
                .buttonStyle(.borderless)
            } else {
                Text("双摄尚未就绪，暂时无法新建预设")
            }
        } header: {
            Text(editing == nil ? "保存当前拍摄设置" : "重命名「\(editing?.name ?? "")」")
        } footer: {
            Text("包含镜头、布局、小窗样式、录制模式、画质、HDR、防抖和空间音频偏好。不会更改拍摄地点权限。")
        }
    }

    private func presetRow(_ item: ShootingPreset) -> some View {
        let effective = controls?.adapted(item) ?? item
        let current = effective.configuration == camera.shootingConfiguration
        return HStack {
            Button {
                do {
                    try camera.applyShootingPreset(effective, countingDown: countingDown)
                    onApplied()
                    dismiss()
                } catch { issue = error.localizedDescription }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(item.name).font(.headline).lineLimit(2)
                        if current {
                            Label("当前", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium)).foregroundStyle(.yellow).fixedSize()
                        }
                    }
                    description(item.configuration)
                    if effective != item {
                        Text(current ? "小窗已适配当前取景区" : "应用时将微调小窗位置")
                            .font(.caption).foregroundStyle(.yellow)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy || editing != nil)
            .accessibilityHint("应用拍摄预设")
            Menu {
                Button("重命名") { name = item.name; editing = item }
                Button("删除", role: .destructive) { deleting = item }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .disabled(editing != nil)
            .accessibilityLabel("管理\(item.name)")
        }
    }

    private func clearName() {
        editing = nil
        name = ""
    }

    private func save(_ value: ShootingConfiguration) {
        do {
            try store.save(name: name, configuration: value, replacing: editing?.id)
            clearName()
        } catch { issue = error.localizedDescription }
    }

    private func description(_ value: ShootingConfiguration) -> some View {
        let a = camera.lensName(forID: value.cameraAID) ?? "缺失镜头"
        let b = camera.lensName(forID: value.cameraBID) ?? "缺失镜头"
        let lenses = value.layout == .pictureInPicture && value.framing.primarySlot == .b ? "\(b) + \(a)" : "\(a) + \(b)"
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(lenses) · \(value.layout.displayName) · \(value.mode.displayName)")
            Text("\(value.preset.displayName) \(value.preset.frameRateText) · \(value.hdr ? "10-bit HDR" : "SDR")")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
