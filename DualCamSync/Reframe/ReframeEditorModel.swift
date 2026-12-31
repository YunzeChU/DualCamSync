import AVFoundation
import CoreGraphics
import Foundation
import Observation
import PhotosUI
import SwiftUI

@MainActor
@Observable
final class ReframeEditorModel {
    let player = AVPlayer()
    private(set) var source: ReframeSource?
    private(set) var plan: ReframePlan?
    private(set) var edit = ReframeEdit()
    private(set) var position: Double = 0
    private(set) var playing = false
    private(set) var playbackFailed = false
    private(set) var work = ReframeWork()
    private(set) var progress: Double = 0
    private(set) var pendingOutput: URL?
    private(set) var status: String?
    var issue: String?
    var syncChange: ReframeSyncChange?
    var draft: ReframeEdit?
    var trialOffset: Double?
    private var savedEdit: ReframeEdit?
    private(set) var files: ReframeFiles?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var sharedURLs = Set<URL>()

    #if DEBUG && targetEnvironment(simulator)
    private(set) var previewStill: CGImage?

    /// AVPlayerLayer 在离屏截图中不输出画面，展示测试合成计划实际生成的一帧。
    func installPreviewFixture(source: ReframeSource, plan: ReframePlan, edit: ReframeEdit, still: CGImage) {
        self.source = source
        install(plan, edit: edit, at: 0)
        previewStill = still
    }
    #endif

    var canEdit: Bool { plan != nil && !work.busy && pendingOutput == nil }
    var hasUnsavedWork: Bool { pendingOutput != nil || edit != (savedEdit ?? ReframeEdit()) }
    var duration: Double { plan?.duration ?? 0 }
    var frame: Double { source?.frameDuration ?? 1.0 / 30 }
    var needsRender: Bool { draft != nil || syncChange != nil || trialOffset != nil }
    var canExport: Bool { canEdit && !needsRender && !playbackFailed }
    var displayedEdit: ReframeEdit { draft ?? edit }

    func load(_ items: [PhotosPickerItem]) {
        guard items.count == 2 else { issue = ReframeFileIssue.chooseTwo.localizedDescription; return }
        guard let token = work.begin(.importing) else { return }
        pause()
        status = nil
        operation = Task {
            defer { finish(token) }
            do {
                let pair = try await ReframeFiles.importPair(items)
                try Task.checkCancellation()
                let source = try await ReframeSource.open(a: pair.a, b: pair.b)
                try Task.checkCancellation()
                let initial = ReframeEdit()
                let preview = try source.compose(initial)
                try Task.checkCancellation()
                // 所有步骤成功之后才替换旧编辑。导入失败、取消或选错数量均保留旧项目。
                clearPreview()
                self.files = pair
                self.source = source
                install(preview, edit: initial, at: 0)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func install(_ next: ReframePlan, edit: ReframeEdit, at time: Double) {
        pause()
        plan = next
        self.edit = edit
        self.edit.switchTimes = next.switchTimes
        draft = nil
        playbackFailed = false
        player.replaceCurrentItem(with: next.makePlayerItem())
        seek(to: time)
    }

    func apply(_ next: ReframeEdit) {
        draft = nil
        guard canEdit, next != edit, let source else { return }
        do {
            let newPlan = try source.compose(next)
            install(newPlan, edit: next, at: position)
            status = nil
        } catch { issue = error.localizedDescription }
    }

    func addCut() {
        pause()
        guard let candidate = edit.addingCut(at: position, duration: duration, frameDuration: frame) else {
            issue = "请在片段中间选择一个尚未标记的画面，开头请改用“开场主画面”。"
            return
        }
        apply(candidate)
    }

    func removeCut(_ time: Double) {
        var candidate = edit
        candidate.switchTimes.removeAll { $0 == time }
        apply(candidate)
    }

    func requestOffset(_ seconds: Double) {
        guard canEdit, let source, seconds.isFinite else { return }
        let offset = min(max(seconds, source.offsetBounds.lowerBound), source.offsetBounds.upperBound)
        guard let change = ReframeSyncChange(edit: edit, offset: offset,
                                             duration: source.commonDuration(offsetB: offset),
                                             frameDuration: frame) else {
            issue = ReframeError.noOverlap.localizedDescription
            return
        }
        if change.dropped > 0 {
            pause()
            syncChange = change
        } else {
            apply(change.updated)
        }
    }

    func pause() {
        if playing { refreshPosition() }
        player.pause()
        playing = false
    }

    func suspendEditing() {
        pause()
        draft = nil
        trialOffset = nil
    }

    func togglePlayback() {
        guard !work.busy, !needsRender, !playbackFailed, duration > 0 else { return }
        if playing { pause(); return }
        if position >= duration - frame / 2 { seek(to: 0) }
        playing = true
        player.play()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, duration > 0 else { return }
        position = min(max(0, seconds), max(0, duration - frame))
        let time = CMTime(seconds: position, preferredTimescale: 60_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// 由预览视图驱动，暂停时不改进度，避免拖动后被前一个异步 seek 回写。
    func refreshPosition() {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            playing = false
            playbackFailed = true
            return
        }
        guard playing else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        position = max(0, min(duration, seconds))
        if player.timeControlStatus == .paused { playing = false }
    }

    func retryPreview() {
        guard let plan, !work.busy else { return }
        install(plan, edit: edit, at: position)
    }

    func export() {
        guard canExport, let files, let plan, let token = work.begin(.exporting) else { return }
        pause()
        status = nil
        progress = 0
        operation = Task {
            defer { finish(token) }
            var output: URL?
            do {
                try Task.checkCancellation()
                let url = try files.makeOutputURL(estimatedBytes: plan.estimatedExportBytes)
                output = url
                try await plan.export(to: url) { [weak self] value in
                    guard let self, self.work.token == token, self.work.phase == .exporting,
                          value.isFinite else { return }
                    self.progress = max(self.progress, min(1, value))
                }
                try Task.checkCancellation()
                guard work.beginSaving(after: token) else { throw CancellationError() }
                pendingOutput = url
                await save(url, with: files)
            } catch {
                if let output { files.discardOutput(output) }
                if Task.isCancelled { status = "已取消导出，编辑仍保留" }
                else { issue = "导出失败。\(error.localizedDescription) 可以重试，原片未改动。" }
            }
        }
    }

    func retrySaving() {
        guard let files, let pendingOutput, let token = work.begin(.saving) else { return }
        pause()
        operation = Task {
            defer { finish(token) }
            await save(pendingOutput, with: files)
        }
    }

    private func save(_ url: URL, with files: ReframeFiles) async {
        do {
            try await files.saveCopy(url)
            pendingOutput = nil
            savedEdit = edit
            status = "已另存合成视频到相册，两段原片未改动"
            if !sharedURLs.contains(url) { files.discardOutput(url) }
        } catch {
            issue = "\(error.localizedDescription)。合成片仍在本次编辑中，可重试保存或分享。"
        }
    }

    func discardPendingOutput() {
        guard !work.busy, let pendingOutput else { return }
        if !sharedURLs.contains(pendingOutput) { files?.discardOutput(pendingOutput) }
        self.pendingOutput = nil
    }

    /// 分享活动关闭后仍可能异步读取。已分享的文件由目录所有者析构时统一清理。
    func prepareShare(_ url: URL) {
        pause()
        sharedURLs.insert(url)
    }

    func cancel() {
        guard work.canCancel else { return }
        work.cancel()
        operation?.cancel()
    }

    private func finish(_ token: UUID) {
        guard token == work.token else { return }
        operation = nil
        work.finish(token)
    }

    func clearPreview() {
        suspendEditing()
        player.replaceCurrentItem(with: nil)
        plan = nil
        source = nil
        savedEdit = nil
        pendingOutput = nil
        syncChange = nil
        sharedURLs.removeAll()
        status = nil
        playbackFailed = false
        position = 0
        edit = ReframeEdit()
        files = nil
    }
}
