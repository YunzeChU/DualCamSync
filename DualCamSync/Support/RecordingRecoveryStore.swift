import Foundation

/// Completed or interrupted recordings awaiting a user decision. Application
/// Support survives launches and is not automatically purged like temporary files.
enum RecordingRecoveryStore {
    private static let fallbackRegistryKey = "recovery.pendingVideoPaths"
    private static let savedCopiesKey = "recovery.savedLocalCopyPaths"
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RecoverableRecordings", isDirectory: true)
    }

    static func recordings(in folder: URL = directory) -> [URL] {
        let stored = ((try? FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? [])
            .filter {
                ["mp4", "mov"].contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        let fallback = folder.standardizedFileURL == directory.standardizedFileURL
            ? (UserDefaults.standard.stringArray(forKey: fallbackRegistryKey) ?? []).map { URL(fileURLWithPath: $0) }
            : []
        return Array(Set(stored + fallback)).filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func remember(_ urls: [URL]) {
        UserDefaults.standard.set(urls.map(\.path), forKey: fallbackRegistryKey)
    }

    static func savedLocalCopies() -> Set<URL> {
        Set((UserDefaults.standard.stringArray(forKey: savedCopiesKey) ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) })
    }

    static func rememberSavedLocalCopies(_ urls: Set<URL>) {
        UserDefaults.standard.set(urls.map(\.path), forKey: savedCopiesKey)
    }

    /// Never overwrite a recording. If moving fails (for example low storage),
    /// keep the original URL accessible for retry/export in the current launch.
    static func preserve(_ urls: [URL], in folder: URL = directory) -> [URL] {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        var retained: [URL] = []
        for url in urls where files.fileExists(atPath: url.path) {
            if url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL {
                retained.append(url)
                continue
            }
            let destination = folder.appendingPathComponent(
                UUID().uuidString + "_" + url.lastPathComponent)
            do {
                try files.moveItem(at: url, to: destination)
                retained.append(destination)
            } catch {
                retained.append(url)
            }
        }
        return retained
    }
}
