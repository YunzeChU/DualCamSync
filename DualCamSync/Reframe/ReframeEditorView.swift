import PhotosUI
import SwiftUI
import UIKit

@MainActor
struct ReframeEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var editor: ReframeEditorModel
    @State private var selecting = false
    @State private var selection: [PhotosPickerItem] = []
    @State private var confirmation: Action?
    @State private var share: ReframeShare?
    @State private var scrollState = CapturePanelScrollState()

    init() {
        _editor = State(initialValue: ReframeEditorModel())
    }

    #if DEBUG && targetEnvironment(simulator)
    init(model: ReframeEditorModel) {
        _editor = State(initialValue: model)
    }
    #endif

    private enum Action {
        case exit, replace, discard
        var label: String {
            switch self {
            case .exit: return "放弃并关闭"
            case .replace: return "重新选片"
            case .discard: return "放弃临时合成片"
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                Group {
                    if let plan = editor.plan, let source = editor.source {
                        workspace(plan: plan, source: source)
                    } else {
                        startView
                    }
                }
                .disabled(editor.work.busy)
                if editor.work.busy { progressCard }
            }
            .navigationTitle("拍后合成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { request(.exit) }.disabled(editor.work.busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editor.plan != nil {
                        Button("导出到相册") { editor.export() }.disabled(!editor.canExport)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .photosPicker(isPresented: $selecting, selection: $selection, maxSelectionCount: 2,
                      selectionBehavior: .ordered, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            editor.load(items)
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { editor.suspendEditing() } }
        .sheet(item: $share) { data in ReframeShareSheet(data: data) }
        .confirmationDialog(editor.pendingOutput == nil ? "放弃未保存的编辑？" : "放弃尚未存入相册的合成片？",
                            isPresented: Binding(get: { confirmation != nil },
                                                 set: { if !$0 { confirmation = nil } }),
                            titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.label, role: .destructive) { perform(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == .discard
                 ? "只移除临时成片，当前构图和两段原片仍保留。"
                 : "未保存的编辑和临时合成片将被清理，两段原片不受影响。")
        }
        .alert("拍后合成", isPresented: Binding(get: { editor.issue != nil },
                                              set: { if !$0 { editor.issue = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(editor.issue ?? "") }
        .alert("共同片段变短", isPresented: Binding(get: { editor.syncChange != nil },
                                               set: { if !$0 { editor.syncChange = nil } }),
               presenting: editor.syncChange) { change in
            Button("取消", role: .cancel) {}
            Button("校时并移除", role: .destructive) { editor.apply(change.updated) }
        } message: { change in
            Text("调整后仅保留 \(ReframeClock.label(change.duration))，将移除超出范围的 \(change.dropped) 个切换点。")
        }
    }

    private var startView: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height && proxy.size.width >= 540
            let layout = wide ? AnyLayout(HStackLayout(spacing: 28)) : AnyLayout(VStackLayout(spacing: 32))
            ScrollView {
                layout {
                    VStack(alignment: .leading, spacing: wide ? 12 : 20) {
                        Image(systemName: "pip")
                            .font(.system(size: wide ? 36 : 50, weight: .light)).foregroundStyle(.yellow)
                        Text("把两段视频合成画中画").font(.title2.bold())
                        Label("第一段是 A，第二段是 B。画幅跟随 A。", systemImage: "1.circle")
                        Label("拖动小窗，选定交换画面的时刻。", systemImage: "2.circle")
                        Label("校准开头，只导出两片重叠部分。", systemImage: "3.circle")
                    }
                    .frame(maxWidth: 440, alignment: .leading)
                    VStack(alignment: .leading, spacing: 14) {
                        Button { request(.replace) } label: {
                            Label("选择两段视频", systemImage: "photo.on.rectangle")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                        Text("建议选择同一次「分别保存」的两段视频。只读取所选视频，导出时另存，不修改原片。")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.82))
                    }
                    .frame(maxWidth: wide ? min(proxy.size.width * 0.36, 320) : 440, alignment: .leading)
                }
                .padding(wide ? 16 : 24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height * (wide ? 1 : 0.9))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func workspace(plan: ReframePlan, source: ReframeSource) -> some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height && proxy.size.width >= 540
            let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 12))
            layout {
                ReframePlayback(editor: editor, plan: plan)
                    .frame(width: wide ? proxy.size.width * 0.53 : nil,
                           height: wide ? nil : max(160, proxy.size.height * 0.52))
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let url = editor.pendingOutput, let files = editor.files {
                            pendingActions(files: files, url: url)
                        }
                        if let status = editor.status {
                            Text(status).font(.subheadline).foregroundStyle(.yellow)
                        }
                        ReframeControls(editor: editor, source: source, plan: plan, hasMore: scrollState.hasMore)
                            .disabled(!editor.canEdit)
                        Button("重新选片") { request(.replace) }
                            .buttonStyle(.bordered)
                            .disabled(editor.needsRender)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, CapturePanelScrollState.bottomPadding)
                }
                .id(editor.pendingOutput)
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.visible)
                .scrollIndicatorsFlash(onAppear: true)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    CapturePanelScrollState.moreBelow(contentHeight: geometry.contentSize.height,
                                                      visibleEnd: geometry.visibleRect.maxY,
                                                      viewportHeight: geometry.containerSize.height)
                } action: { _, hasMore in
                    scrollState.hasMore = hasMore
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private func pendingActions(files: ReframeFiles, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("已合成，尚未存入相册", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.yellow)
            Button("重试保存") { editor.retrySaving() }
            Button("分享或存到文件") {
                editor.prepareShare(url)
                share = ReframeShare(files: files, url: url)
            }
            Button("放弃临时合成片，继续编辑", role: .destructive) { request(.discard) }
        }
        .buttonStyle(.bordered)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
    }

    private var progressCard: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(spacing: 14) {
                if editor.work.cancelling {
                    ProgressView("正在取消，请稍候")
                } else {
                    switch editor.work.phase {
                    case .idle: EmptyView()
                    case .importing: ProgressView("正在读取两段原片")
                    case .exporting:
                        ProgressView(value: editor.progress) {
                            Text("正在合成 \(Int(editor.progress * 100))%")
                        }
                    case .saving: ProgressView("正在另存到相册")
                    }
                }
                if editor.work.canCancel {
                    Button("取消", role: .cancel) { editor.cancel() }.buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: 280)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private func request(_ action: Action) {
        guard !editor.work.busy else { return }
        editor.pause()
        if editor.hasUnsavedWork { confirmation = action }
        else { perform(action) }
    }

    private func perform(_ action: Action) {
        guard !editor.work.busy else { return }
        switch action {
        case .exit:
            editor.clearPreview()
            dismiss()
        case .replace:
            selecting = true
        case .discard:
            editor.discardPendingOutput()
        }
    }
}

private struct ReframeShare: Identifiable {
    let id = UUID()
    let files: ReframeFiles
    let url: URL
}

private struct ReframeShareSheet: UIViewControllerRepresentable {
    let data: ReframeShare
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [data.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { [owner = data.files] _, _, _, _ in
            // 系统活动可能晚于 SwiftUI 表单消失才读取文件。
            withExtendedLifetime(owner) {}
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
