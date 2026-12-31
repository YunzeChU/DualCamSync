import Foundation
import PhotosUI
import SwiftUI
import XCTest
@testable import DualCamSync

/// 只用测试沙箱内的微型数据，验证文件所有权。不会打开相册、相机或真实视频。
final class ReframeFilesTests: XCTestCase {
    private struct Fixture: Sendable {
        let root: URL
        let sources: [URL]
        let storage: ReframeStorage

        init(free: Int64 = 1_000_000_000) throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory
            sources = [directory.appendingPathComponent("first.mp4"), directory.appendingPathComponent("second.mov")]
            storage = ReframeStorage(root: directory.appendingPathComponent("work", isDirectory: true)) { _ in free }
            try Data([41, 42, 43]).write(to: sources[0])
            try Data([85, 86]).write(to: sources[1])
        }

        func pair() async throws -> ReframeFiles {
            try await ReframeFiles.assemble(storage: storage) {
                try ReframePickedVideo(copying: sources[$0], storage: storage)
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    func testReserveCannotWrapAndRejectsUnknownOrEmptyBytes() {
        let reserve = ReframeStorage.reserve
        XCTAssertFalse(ReframeStorage.fits(1, available: Int64.min))
        XCTAssertFalse(ReframeStorage.fits(0, available: Int64.max))
        XCTAssertFalse(ReframeStorage.fits(Int64.max, available: Int64.max))
        XCTAssertFalse(ReframeStorage.fits(99, available: reserve + 98))
        XCTAssertTrue(ReframeStorage.fits(99, available: reserve + 99))
    }

    func testPickerRejectsIncompleteAndRepeatedSelectionWithoutLoadingAnything() async throws {
        let item = PhotosPickerItem(itemIdentifier: UUID().uuidString)
        let selections: [[PhotosPickerItem]] = [[], [item], [item, item], [item, item, item]]
        for items in selections {
            do {
                _ = try await ReframeFiles.importPair(items)
                XCTFail("Only two distinct selections may proceed")
            } catch {
                XCTAssertEqual(error as? ReframeFileIssue, items.count == 2 ? .sameMovie : .chooseTwo)
            }
        }
    }

    @MainActor
    func testWorkspaceCleanupLeavesUnrelatedFilesIntact() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var files: ReframeFiles? = try await fixture.pair()
        let owned = try XCTUnwrap(files?.a)
        let unrelated = owned.deletingLastPathComponent().appendingPathComponent("unowned.mp4")
        try Data([1]).write(to: unrelated)
        let fake = fixture.storage.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        XCTAssertFalse(fixture.storage.owns(fake))
        XCTAssertFalse(fixture.storage.owns(fixture.root))
        files = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1]))
    }

    @MainActor
    func testOrderedPairIsIsolatedAndReplacingItDoesNotTouchOriginalsOrOtherSessions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var old: ReframeFiles? = try await fixture.pair()
        let oldA = try XCTUnwrap(old?.a)
        let oldB = try XCTUnwrap(old?.b)
        XCTAssertEqual(try Data(contentsOf: oldA), Data([41, 42, 43]))
        XCTAssertEqual(try Data(contentsOf: oldB), Data([85, 86]))
        XCTAssertNotEqual(oldA.lastPathComponent, fixture.sources[0].lastPathComponent)
        XCTAssertEqual(oldA.deletingLastPathComponent(), oldB.deletingLastPathComponent())
        let newer = try await fixture.pair()
        XCTAssertNotEqual(oldA.deletingLastPathComponent(), newer.a.deletingLastPathComponent())
        let output = try newer.makeOutputURL(estimatedBytes: 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try Data([11]).write(to: output)
        old?.discardOutput(output)
        old?.discardOutput(oldA)
        old?.discardOutput(fixture.sources[0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldA.path))
        old = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldB.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newer.a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: fixture.sources[0]), Data([41, 42, 43]))
        XCTAssertEqual(try Data(contentsOf: fixture.sources[1]), Data([85, 86]))
        newer.discardOutput(output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testCancelledSecondSelectionAndImportFailureReleaseOnlyWorkFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for cancelled in [false, true] {
            do {
                _ = try await ReframeFiles.assemble(storage: fixture.storage) { index in
                    if index == 1 {
                        if cancelled { throw CancellationError() }
                        throw ReframeFileIssue.importFailed
                    }
                    return try ReframePickedVideo(copying: fixture.sources[index], storage: fixture.storage)
                }
                XCTFail("An incomplete pair cannot be opened")
            } catch is CancellationError {
                XCTAssertTrue(cancelled)
            } catch {
                XCTAssertFalse(cancelled)
                XCTAssertEqual(error as? ReframeFileIssue, .importFailed)
            }
            let leftover = try FileManager.default.contentsOfDirectory(atPath: fixture.storage.root.path)
            XCTAssertTrue(leftover.isEmpty)
            XCTAssertTrue(fixture.sources.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    @MainActor
    func testLowSpaceRejectsCopyExportAndAlbumSaveWithoutDeletingOutput() async throws {
        let fixture = try Fixture(free: ReframeStorage.reserve + 3)
        defer { fixture.remove() }
        let files = try await fixture.pair()
        XCTAssertThrowsError(try files.makeOutputURL(estimatedBytes: 4)) {
            XCTAssertEqual($0 as? ReframeFileIssue, .lowSpace)
        }
        let url = try files.makeOutputURL(estimatedBytes: 3)
        try Data([5, 6, 7, 8]).write(to: url)
        XCTAssertThrowsError(try ReframePickedVideo(copying: url, storage: fixture.storage)) {
            XCTAssertEqual($0 as? ReframeFileIssue, .lowSpace)
        }
        do {
            try await files.saveCopy(url) { _ in XCTFail("Must not submit to Photos"); return true }
            XCTFail("Should detect that the actual file is larger than estimated")
        } catch { XCTAssertEqual(error as? ReframeFileIssue, .lowSpace) }
        XCTAssertEqual(try Data(contentsOf: url), Data([5, 6, 7, 8]))
    }

    @MainActor
    func testSaveRequiresOwnedOutputAndKeepsFailedCopyForRetryExactlyOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = try await fixture.pair()
        let output = try files.makeOutputURL(estimatedBytes: 12)
        for invalid in [files.a, fixture.sources[1], output] {
            do {
                try await files.saveCopy(invalid) { _ in XCTFail("No permission for this path"); return false }
                XCTFail("An input or incomplete output cannot be saved")
            } catch { XCTAssertEqual(error as? ReframeFileIssue, .invalidOutput) }
        }
        try Data([13, 42]).write(to: output)
        do {
            try await files.saveCopy(output) { _ in
                files.discardOutput(output)
                XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
                do {
                    try await files.saveCopy(output) { _ in XCTFail("A duplicate request must wait"); return false }
                    XCTFail("An in-flight destination cannot be resubmitted")
                } catch { XCTAssertEqual(error as? ReframeFileIssue, .saveInProgress) }
                return false
            }
            XCTFail("Expected failure from simulated save")
        } catch { XCTAssertEqual(error as? ReframeFileIssue, .saveFailed) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        try await files.saveCopy(output) { $0 == output }
        try await files.saveCopy(output) { _ in XCTFail("A confirmed save must not repeat"); return false }
    }
}
