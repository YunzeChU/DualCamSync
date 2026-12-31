import SwiftUI

@MainActor
struct ReframeControls: View {
    let editor: ReframeEditorModel
    let source: ReframeSource
    let plan: ReframePlan
    @State private var changingWidth = false
    @State private var adjustingOffset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("共同画面 \(ReframeClock.label(plan.duration))", systemImage: "film")
                Spacer()
                Text(plan.audioSlot.map { "声音 · \($0.displayName)" } ?? "无声音")
                    .foregroundStyle(plan.audioSlot == nil ? Color.orange : Color.secondary)
            }
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            ForEach(plan.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.footnote)
            }
            HStack {
                Text("开场主画面")
                Spacer()
                Picker("开场主画面", selection: Binding(get: { editor.edit.primarySlot }, set: { slot in
                    var result = editor.edit
                    result.primarySlot = slot
                    editor.apply(result)
                })) {
                    ForEach(CameraSlot.allCases) { slot in Text(slot.displayName).tag(slot) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 160)
                .disabled(editor.needsRender)
            }
            cutting
            Divider()
            resizing
            Divider()
            synchronizing
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text("只导出重叠部分，合成画幅跟随 A。")
                Text("A  \(ReframeClock.label(source.durationA))　B  \(ReframeClock.label(source.durationB))")
                    .monospacedDigit()
                Text("\(renderDimensions) · \(plan.isHDR ? "HDR" : "SDR") · 预估 \(ByteCountFormatter.string(fromByteCount: plan.estimatedExportBytes, countStyle: .file))")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var renderDimensions: String {
        String(format: "%.0f × %.0f", Double(plan.renderSize.width), Double(plan.renderSize.height))
    }

    private var cutting: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { editor.addCut() } label: {
                Label("在此交换", systemImage: "arrow.triangle.2.circlepath")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
            .disabled(editor.needsRender || plan.duration <= source.frameDuration)
            if plan.switchTimes.isEmpty {
                Text("拖动进度条，或逐帧定位后添加切换点。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("切换点 · \(plan.switchTimes.count)").font(.subheadline.weight(.medium))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(plan.switchTimes, id: \.self) { time in
                            HStack(spacing: 0) {
                                Button {
                                    editor.pause()
                                    editor.seek(to: time)
                                } label: {
                                    Text("\(ReframeClock.label(time)) → \(editor.edit.primary(at: time).displayName)")
                                        .monospacedDigit().padding(.leading, 12)
                                        .frame(minHeight: 44)
                                }
                                .accessibilityLabel("定位 \(ReframeClock.label(time))")
                                Button { editor.removeCut(time) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("移除 \(ReframeClock.label(time)) 的切换点")
                            }
                            .buttonStyle(.plain)
                            .background(.white.opacity(0.1), in: Capsule())
                        }
                    }
                }
                .disabled(editor.needsRender)
            }
        }
    }

    private var resizing: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("小窗大小")
                Spacer()
                Text("\(Int((editor.displayedEdit.widthFraction * 100).rounded()))%")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(editor.displayedEdit.widthFraction) }, set: { value in
                let changed = editor.edit.positioned(center: editor.edit.center, width: CGFloat(value))
                if changingWidth { editor.draft = changed }
                else { editor.apply(changed) }
            }), in: Double(PiPComposition.minimumWidthFraction)...Double(PiPComposition.maximumWidthFraction),
                   onEditingChanged: { changing in
                changingWidth = changing
                if changing { editor.pause() }
                else if let draft = editor.draft { editor.apply(draft) }
            })
            .accessibilityLabel("小窗大小")
            .disabled(adjustingOffset)
            .tint(.yellow)
            HStack {
                Text("暂停后拖动小窗，松手更新整段。")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("复位小窗") {
                    let value = PiPComposition.default
                    editor.apply(editor.edit.positioned(center: value.center, width: value.widthFraction))
                }
                .font(.footnote.weight(.medium))
                .disabled(editor.needsRender)
            }
        }
    }

    private var synchronizing: some View {
        let offset = editor.trialOffset ?? editor.edit.offsetB
        let limits = source.offsetBounds
        return DisclosureGroup("手动校时") {
            VStack(alignment: .leading, spacing: 10) {
                Text(ReframeSyncChange.description(offset))
                    .monospacedDigit().font(.subheadline.weight(.semibold))
                Text("共同画面 \(ReframeClock.label(source.commonDuration(offsetB: offset)))")
                    .monospacedDigit().font(.footnote).foregroundStyle(.secondary)
                if limits.lowerBound < limits.upperBound {
                    Slider(value: Binding(get: { editor.trialOffset ?? editor.edit.offsetB }, set: { seconds in
                        if adjustingOffset { editor.trialOffset = seconds }
                        else { editor.requestOffset(seconds) }
                    }), in: limits, onEditingChanged: { adjusting in
                        adjustingOffset = adjusting
                        if adjusting { editor.pause() }
                        else if let value = editor.trialOffset {
                            editor.trialOffset = nil
                            editor.requestOffset(value)
                        }
                    })
                    .tint(.yellow)
                    .accessibilityLabel("两段开头偏移")
                    .accessibilityValue(ReframeSyncChange.description(offset))
                    HStack {
                        Text("跳过 A 开头")
                        Spacer()
                        Text("跳过 B 开头")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("−1 帧") { editor.requestOffset(offset - source.frameDuration) }
                            .disabled(offset <= limits.lowerBound)
                        Spacer()
                        Button("对齐开头") { editor.requestOffset(0) }.disabled(offset == 0)
                        Spacer()
                        Button("+1 帧") { editor.requestOffset(offset + source.frameDuration) }
                            .disabled(offset >= limits.upperBound)
                    }
                    .font(.subheadline)
                    .buttonStyle(.bordered)
                    .disabled(adjustingOffset)
                    Text("已有切换点按合成视频的时间保留。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
        .tint(.yellow)
        .disabled(changingWidth)
    }
}
