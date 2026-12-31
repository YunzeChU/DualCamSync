import SwiftUI
import UIKit
import AVFoundation

/// Capture the selected file and its saved state before presenting the dialog.
struct PendingVideoDeletion {
    let url: URL
    let saved: Bool

    func canProceed(in files: [URL], alreadySaved: Bool, canManage: Bool) -> Bool {
        canManage && saved == alreadySaved && files.contains(url)
    }

    var message: String {
        let name = RecordingRecoveryStore.displayName(for: url)
        let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        let identifier = created?.formatted(date: .numeric, time: .standard) ?? url.lastPathComponent
        let consequence = saved ? "相册中的视频会保留。" : "这段视频尚未存入相册，删除后无法恢复。"
        return "\(name) · \(identifier)\n\(consequence)"
    }
}

struct PendingRecordingsView: View {
    let camera: CameraManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var deletionCandidate: PendingVideoDeletion?
    @State private var report: String?

    var body: some View {
        NavigationStack {
            List {
                if camera.pendingVideoURLs.isEmpty {
                    ContentUnavailableView {
                        Label(report ?? "暂无待保存视频", systemImage: "tray")
                    }
                } else {
                    recoveryActions
                    Section("本地视频（\(camera.pendingVideoURLs.count)）") {
                        ForEach(camera.pendingVideoURLs, id: \.self) { url in
                            movieRow(url, saved: camera.isAlreadySavedVideo(url))
                        }
                    }
                }
            }
            .navigationTitle("待保存视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.frame(minHeight: 44)
                }
            }
            .confirmationDialog("删除这段本地视频？", isPresented: Binding(
                get: { deletionCandidate != nil },
                set: { if !$0 { deletionCandidate = nil } }
            ), titleVisibility: .visible, presenting: deletionCandidate) { candidate in
                Button("删除本地文件", role: .destructive) {
                    guard candidate.canProceed(in: camera.pendingVideoURLs,
                                               alreadySaved: camera.isAlreadySavedVideo(candidate.url),
                                               canManage: camera.canManagePendingVideos) else { return }
                    camera.discardPendingVideo(candidate.url)
                    report = camera.pendingVideoURLs.contains(candidate.url) ? "本地文件未删除，请重试" : nil
                }
                Button("取消", role: .cancel) {}
            } message: { candidate in
                Text(candidate.message)
            }
        }
    }

    private var recoveryActions: some View {
        Section {
            if camera.isSavingVideos {
                Label(camera.orientationLocked ? "录制结束后继续保存" : "正在逐段保存…",
                      systemImage: "clock")
            } else if let report {
                Text(report).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if camera.hasVideosToRetry {
                Button { retry() } label: {
                    Label("重试保存全部未存视频", systemImage: "arrow.clockwise")
                        .frame(minHeight: 44)
                }
                .disabled(!camera.canManagePendingVideos)
                Button {
                    guard camera.canManagePendingVideos,
                          let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                } label: {
                    Label("检查相册权限", systemImage: "gearshape").frame(minHeight: 44)
                }
                .disabled(!camera.canManagePendingVideos)
            }
        } footer: {
            Text("中断的录制可能不完整，可先导出到“文件”。已存入相册的副本不会重复导入。")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func retry(_ selected: URL? = nil) {
        guard camera.canManagePendingVideos else { return }
        report = nil
        camera.retryPendingVideoSaves(only: selected) { report = $0 }
    }

    private func movieRow(_ url: URL, saved: Bool) -> some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        return VStack(alignment: .leading, spacing: 8) {
            PendingMovieInfo(url: url, inspect: camera.canManagePendingVideos)
            if saved {
                Text("已存入相册 · 本地副本待清理").font(.caption).foregroundStyle(.secondary)
            }
            layout {
                if !saved {
                    Button { retry(url) } label: {
                        Text("重试保存").frame(minWidth: 44, minHeight: 44)
                    }
                }
                if typeSize < .xxLarge { Spacer(minLength: 0) }
                ShareLink(item: url) {
                    Label("导出", systemImage: "square.and.arrow.up")
                        .frame(minWidth: 44, minHeight: 44)
                }
                if typeSize < .xxLarge { Spacer(minLength: 0) }
                Button(role: .destructive) {
                    guard camera.canManagePendingVideos else { return }
                    deletionCandidate = PendingVideoDeletion(url: url, saved: saved)
                } label: {
                    Label("删除", systemImage: "trash").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("删除本地\(RecordingRecoveryStore.displayName(for: url))")
            }
            .buttonStyle(.borderless)
            .disabled(!camera.canManagePendingVideos)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

private struct PendingMovieInfo: View {
    let url: URL
    let inspect: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var thumbnail: UIImage?
    @State private var detail = ""
    @State private var previewUnavailable = false

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Image(systemName: "film")
                }
            }
            .frame(width: 68, height: 52)
            .background(.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(RecordingRecoveryStore.displayName(for: url)).font(.headline)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                if previewUnavailable {
                    Text("暂时无法预览，文件可能不完整，仍可导出")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: inspect) {
            guard inspect, thumbnail == nil else { return }
            if let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]) {
                let date = values.creationDate?.formatted(date: .numeric, time: .standard)
                let size = values.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
                detail = [date, size].compactMap { $0 }.joined(separator: " · ")
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            do {
                let frame = try await generator.image(at: .zero)
                guard !Task.isCancelled else { return }
                thumbnail = UIImage(cgImage: frame.image)
                previewUnavailable = false
            } catch {
                if !Task.isCancelled { previewUnavailable = true }
            }
        }
    }
}
