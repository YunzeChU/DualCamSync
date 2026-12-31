import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum ReframeFileIssue: LocalizedError, Equatable {
    case chooseTwo, sameMovie, importFailed, storageUnavailable, lowSpace
    case invalidOutput, saveInProgress, saveFailed

    var errorDescription: String? {
        switch self {
        case .chooseTwo: return "请按 A、B 顺序选择两段视频"
        case .sameMovie: return "请选择两段不同的视频"
        case .importFailed: return "视频导入失败，请确认原片可在本机播放后重试"
        case .storageUnavailable: return "无法检查本机剩余空间，请稍后重试"
        case .lowSpace: return "本机空间不足，请释放空间后重试，或选择较短的视频"
        case .invalidOutput: return "找不到本次导出的完整视频，请重新导出"
        case .saveInProgress: return "视频正在存入相册，请稍候"
        case .saveFailed: return "未能存入相册，请检查照片写入权限和空间，也可以导出到文件"
        }
    }
}

/// 只有系统选择器交付的视频才会经过此入口。离开 importing 回调前拷贝文件，
/// 不索取原片就地编辑权限，也不把整个视频加载为 Data。
struct ReframePickedVideo: Transferable {
    fileprivate let stage: ReframeWorkspace
    fileprivate let url: URL

    init(copying source: URL, storage: ReframeStorage = .live) throws {
        let stage = try ReframeWorkspace(storage: storage)
        guard let size = ReframeStorage.regularSize(source), size > 0 else {
            throw ReframeFileIssue.importFailed
        }
        try stage.checkSpace(for: size)
        let ext = source.pathExtension.lowercased()
        let copy = stage.newFile(extension: ReframeStorage.movieExtensions.contains(ext) ? ext : "mov")
        try Task.checkCancellation()
        do {
            try FileManager.default.copyItem(at: source, to: copy)
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            throw ReframeFileIssue.lowSpace
        }
        try Task.checkCancellation()
        guard ReframeStorage.regularSize(copy) == size else { throw ReframeFileIssue.importFailed }
        self.stage = stage
        self.url = copy
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation<ReframePickedVideo>(importedContentType: .movie, shouldAttemptToOpenInPlace: false) { received in
            try ReframePickedVideo(copying: received.file)
        }
    }
}

/// 采集、待保存录制和双片处理使用三个互不扫描的目录。
struct ReframeStorage: Sendable {
    static let reserve: Int64 = 256 * 1_048_576
    fileprivate static let movieExtensions: Set<String> = ["mp4", "mov", "m4v", "3gp", "3g2"]
    fileprivate static let marker = ".dualcam-reframe"
    static let live: ReframeStorage = {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("DualCamSync-Reframe", isDirectory: true)
        let storage = ReframeStorage(root: root) { try RecordingStorageGuard.availableBytes(at: $0) }
        // 每次进程首次打开工具前清除上次异常退出的遗留目录。
        // 此后永不扫描活跃会话，切换前后台或再次导入都不会触发清理。
        storage.removeAbandonedWorkspaces()
        return storage
    }()

    let root: URL
    let capacity: @Sendable (URL) throws -> Int64

    static func fits(_ bytes: Int64, available: Int64) -> Bool {
        bytes > 0 && available >= reserve && bytes <= available - reserve
    }

    static func regularSize(_ url: URL) -> Int64? {
        guard url.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attrs[.size] as? NSNumber)?.int64Value
    }

    fileprivate static func isDirectory(_ url: URL) -> Bool {
        guard url.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attrs[.type] as? FileAttributeType == .typeDirectory
    }

    func owns(_ folder: URL) -> Bool {
        folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path &&
        UUID(uuidString: folder.lastPathComponent) != nil &&
        Self.isDirectory(root) && Self.isDirectory(folder) &&
        Self.regularSize(folder.appendingPathComponent(Self.marker)) == 0
    }

    private func removeAbandonedWorkspaces() {
        guard Self.isDirectory(root),
              let folders = try? FileManager.default.contentsOfDirectory(at: root,
                                                                         includingPropertiesForKeys: nil) else { return }
        for folder in folders { clean(folder) }
    }

    /// 严格检查父目录、会话标记、文件类型和自生成的名称，跳过符号链接与无关文件。
    fileprivate func clean(_ folder: URL) {
        let fm = FileManager.default
        guard owns(folder),
              let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for url in urls where Self.movieExtensions.contains(url.pathExtension) &&
            UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil &&
            Self.regularSize(url) != nil {
            try? fm.removeItem(at: url)
        }
        guard (try? fm.contentsOfDirectory(atPath: folder.path)) == [Self.marker] else { return }
        try? fm.removeItem(at: folder.appendingPathComponent(Self.marker))
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fm.removeItem(at: folder)
        }
    }
}

fileprivate final class ReframeWorkspace: Sendable {
    let storage: ReframeStorage
    let folder: URL

    init(storage: ReframeStorage) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storage.root, withIntermediateDirectories: true)
        guard ReframeStorage.isDirectory(storage.root) else { throw ReframeFileIssue.storageUnavailable }
        let folder = storage.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try Data().write(to: folder.appendingPathComponent(ReframeStorage.marker),
                             options: .withoutOverwriting)
        } catch {
            if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
            throw error
        }
        self.storage = storage
        self.folder = folder
    }

    func newFile(extension ext: String) -> URL {
        folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    func checkSpace(for bytes: Int64) throws {
        guard storage.owns(folder), let free = try? storage.capacity(folder), free >= 0 else {
            throw ReframeFileIssue.storageUnavailable
        }
        guard ReframeStorage.fits(bytes, available: free) else { throw ReframeFileIssue.lowSpace }
    }

    func take(_ picked: ReframePickedVideo) throws -> URL {
        defer { withExtendedLifetime(picked.stage) {} }
        guard storage.owns(picked.stage.folder), storage.owns(folder),
              ReframeStorage.regularSize(picked.url) != nil else { throw ReframeFileIssue.importFailed }
        // 这里只移动已经复制到本工具的暂存文件，选择器传入的 URL 不会逃逸。
        let destination = newFile(extension: picked.url.pathExtension)
        try FileManager.default.moveItem(at: picked.url, to: destination)
        return destination
    }

    deinit { storage.clean(folder) }
}

/// 编辑器、播放器以及导出/分享任务共同持有本次会话，最后一方释放才清理临时副本。
@MainActor
final class ReframeFiles {
    let a: URL
    let b: URL
    private let workspace: ReframeWorkspace
    private var outputs = Set<URL>()
    private var saved = Set<URL>()
    private var saving: URL?

    private init(workspace: ReframeWorkspace, a: URL, b: URL) {
        self.workspace = workspace
        self.a = a
        self.b = b
    }

    nonisolated static func importPair(_ items: [PhotosPickerItem]) async throws -> ReframeFiles {
        guard items.count == 2 else { throw ReframeFileIssue.chooseTwo }
        if items[0] == items[1] { throw ReframeFileIssue.sameMovie }
        if let first = items[0].itemIdentifier, !first.isEmpty, first == items[1].itemIdentifier {
            throw ReframeFileIssue.sameMovie
        }
        return try await assemble(storage: .live) { index in
            guard let value = try await items[index].loadTransferable(type: ReframePickedVideo.self) else {
                throw ReframeFileIssue.importFailed
            }
            return value
        }
    }

    nonisolated static func assemble(storage: ReframeStorage,
                                     load: (Int) async throws -> ReframePickedVideo) async throws -> ReframeFiles {
        do {
            try Task.checkCancellation()
            let workspace = try ReframeWorkspace(storage: storage)
            let a = try workspace.take(try await load(0))
            try Task.checkCancellation()
            let b = try workspace.take(try await load(1))
            try Task.checkCancellation()
            return await ReframeFiles(workspace: workspace, a: a, b: b)
        } catch let issue as ReframeFileIssue { throw issue }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw ReframeFileIssue.lowSpace }
            throw ReframeFileIssue.importFailed
        }
    }

    func makeOutputURL(estimatedBytes: Int64) throws -> URL {
        try workspace.checkSpace(for: estimatedBytes)
        let url = workspace.newFile(extension: "mp4")
        outputs.insert(url)
        return url
    }

    func discardOutput(_ url: URL) {
        guard outputs.contains(url), saving != url, workspace.storage.owns(workspace.folder) else { return }
        if ReframeStorage.regularSize(url) != nil { try? FileManager.default.removeItem(at: url) }
        outputs.remove(url)
        saved.remove(url)
    }

    func saveCopy(_ url: URL) async throws {
        try await saveCopy(url) { file in
            await withCheckedContinuation { completion in
                PhotoLibrarySaver.saveVideos(at: [file]) { imported, _ in
                    completion.resume(returning: imported.contains(file))
                }
            }
        }
    }

    func saveCopy(_ url: URL, using save: (URL) async -> Bool) async throws {
        guard outputs.contains(url), workspace.storage.owns(workspace.folder),
              let size = ReframeStorage.regularSize(url), size > 0 else { throw ReframeFileIssue.invalidOutput }
        if saved.contains(url) { return }
        guard saving == nil else { throw ReframeFileIssue.saveInProgress }
        try workspace.checkSpace(for: size)
        try Task.checkCancellation()
        saving = url
        defer { saving = nil }
        // 相册事务提交后即使界面任务取消，也要等待真实回执，避免重复导入或提前清理。
        guard await save(url) else { throw ReframeFileIssue.saveFailed }
        saved.insert(url)
    }
}
