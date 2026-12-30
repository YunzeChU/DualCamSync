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
    static var outputDirectory: URL {
        directory.appendingPathComponent("Recording", isDirectory: true)
    }

    /// Scan the writer subdirectory exactly once per process, before the first
    /// writer opens. Rebuilding a SwiftUI view must never expose an active movie.
    private static let launchMigration: Void = {
        let old = recoverAtLaunch()
        let saved = savedLocalCopies()
        let recovered = preserve(recordings(in: outputDirectory).filter { !saved.contains($0) })
        remember(Array(Set(old + recovered).union(saved)))
    }()

    static func pendingAtLaunch() -> [URL] {
        _ = launchMigration
        return recordings()
    }

    static func prepareOutputDirectory() throws -> URL {
        _ = launchMigration
        return try prepareDirectory(outputDirectory)
    }

    /// Write into the recovery directory from the first byte. A process exit
    /// between the two movie callbacks must not orphan the first completed file.
    static func prepareDirectory(_ folder: URL = directory) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Only run at launch, before any writers start. Older builds wrote into
    /// tmp first; restrict migration to our own UUID-based output filenames.
    static func recoverAtLaunch(in folder: URL = directory,
                                legacyDirectory: URL = FileManager.default.temporaryDirectory) -> [URL] {
        let knownCopies = folder.standardizedFileURL == directory.standardizedFileURL
            ? savedLocalCopies() : Set<URL>()
        let legacy = ((try? FileManager.default.contentsOfDirectory(
            at: legacyDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles])) ?? []).filter { url in
            let parts = url.deletingPathExtension().lastPathComponent.components(separatedBy: "_")
            guard url.pathExtension == "mp4", parts.count == 3, parts[0] == "DCS",
                  UUID(uuidString: parts[1]) != nil, ["A", "B", "composite"].contains(parts[2]),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true && !knownCopies.contains(url)
        }
        let retained = preserve(legacy, in: folder)
        return Array(Set(recordings(in: folder) + retained).union(knownCopies))
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func displayName(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        if name.hasSuffix("_composite") { return "合成视频" }
        if name.hasSuffix("_A") { return "双路视频 · A" }
        if name.hasSuffix("_B") { return "双路视频 · B" }
        return url.lastPathComponent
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
            .map { path -> URL in
                let original = URL(fileURLWithPath: path)
                // The app container prefix may change after an app update.
                guard original.deletingLastPathComponent().lastPathComponent == directory.lastPathComponent
                else { return original }
                return directory.appendingPathComponent(original.lastPathComponent)
            }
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
