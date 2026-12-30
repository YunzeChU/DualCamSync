import SwiftUI
import UIKit
import AVFoundation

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
                    Button(camera.isSavingVideos ? (camera.isRecording ? "录制结束后继续保存" : "正在逐段保存…") : "逐段重试全部视频") {
                        camera.retryPendingVideoSaves()
                    }
                    .disabled(camera.isSavingVideos || !camera.hasVideosToRetry || camera.isRecording || camera.isFinalizing)
                    Button("打开系统设置检查相册权限") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                Section("待处理视频（\(camera.pendingVideoURLs.count)）") {
                    ForEach(camera.pendingVideoURLs, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 8) {
                            PendingMovieInfo(url: url, inspect: !camera.isRecording && !camera.isFinalizing && !camera.isSavingVideos)
                            if camera.isAlreadySavedVideo(url) {
                                Text("已存入相册 · 本地副本待清理").font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                if !camera.isAlreadySavedVideo(url) {
                                    Button("重试保存") { camera.retryPendingVideoSaves(only: url) }
                                        .disabled(camera.isSavingVideos || camera.isRecording || camera.isFinalizing)
                                    Spacer()
                                }
                                ShareLink(item: url) { Label("导出", systemImage: "square.and.arrow.up") }
                                    .disabled(camera.isSavingVideos)
                                Spacer()
                                Button(role: .destructive) { deletionCandidate = url } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .disabled(camera.isSavingVideos)
                            }
                            .buttonStyle(.borderless)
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

private struct PendingMovieInfo: View {
    let url: URL
    let inspect: Bool
    @State private var thumbnail: UIImage?
    @State private var detail = ""
    @State private var previewUnavailable = false

    var body: some View {
        HStack(spacing: 12) {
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
