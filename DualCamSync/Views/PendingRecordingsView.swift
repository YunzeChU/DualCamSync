import SwiftUI
import UIKit

/// A reachable recovery path for recordings that Photos could not accept.
struct PendingRecordingsView: View {
    let camera: CameraManager
    @Environment(\.dismiss) private var dismiss
    @State private var deletionCandidate: URL?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("这些是尚未存入相册或尚未清理的本地视频。可重试保存，或导出到“文件”。中断的录制可能不完整。已存入相册的本地副本不会重复导入，可导出或删除。删除仅移除本地文件，无法恢复。")
                        .font(.callout)
                    Button(camera.isSavingVideos ? "正在保存…" : "重试保存到相册") {
                        camera.retryPendingVideoSaves()
                    }
                    .disabled(camera.isSavingVideos || !camera.hasVideosToRetry)
                    Button("打开系统设置检查相册权限") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                Section("待处理视频（\(camera.pendingVideoURLs.count)）") {
                    ForEach(camera.pendingVideoURLs, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(url.lastPathComponent).font(.caption).lineLimit(2)
                            if camera.isAlreadySavedVideo(url) {
                                Text("已存入相册 · 本地副本待清理").font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                ShareLink(item: url) { Label("导出", systemImage: "square.and.arrow.up") }
                                Spacer()
                                Button(role: .destructive) { deletionCandidate = url } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .disabled(camera.isSavingVideos)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("待保存视频")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .confirmationDialog("永久删除这段本地视频？", isPresented: Binding(
                get: { deletionCandidate != nil },
                set: { if !$0 { deletionCandidate = nil } }
            ), titleVisibility: .visible) {
                Button("删除视频", role: .destructive) {
                    if let url = deletionCandidate { camera.discardPendingVideo(url) }
                    deletionCandidate = nil
                }
                Button("取消", role: .cancel) { deletionCandidate = nil }
            }
        }
    }
}
