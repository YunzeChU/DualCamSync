import Foundation
import XCTest
@testable import DualCamSync

final class RecordingRecoveryTests: XCTestCase {
    func testLegacyRecoveryOnlyMovesOwnedMovieNamesAndNeverDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tmp = try RecordingRecoveryStore.prepareDirectory(root.appendingPathComponent("tmp"))
        let saved = root.appendingPathComponent("recovery")
        let old = tmp.appendingPathComponent("DCS_\(UUID().uuidString)_B.mp4")
        let other = tmp.appendingPathComponent("DCS_myvideo_B.mp4")
        try Data([1]).write(to: old)
        try Data([2]).write(to: other)
        let files = RecordingRecoveryStore.recoverAtLaunch(in: saved, legacyDirectory: tmp)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(RecordingRecoveryStore.displayName(for: try XCTUnwrap(files.first)), "双路视频 · B")
        XCTAssertEqual(try Data(contentsOf: other), Data([2]))
        XCTAssertEqual(RecordingRecoveryStore.recoverAtLaunch(in: saved, legacyDirectory: tmp), files)
    }

    func testWriterSubdirectoryIsHiddenUntilItsMovieIsRecovered() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try RecordingRecoveryStore.prepareDirectory(root.appendingPathComponent("Recording"))
        let active = writer.appendingPathComponent("DCS_\(UUID().uuidString)_A.mp4")
        try Data([3]).write(to: active)
        XCTAssertTrue(RecordingRecoveryStore.recordings(in: root).isEmpty)
        let restored = RecordingRecoveryStore.preserve(RecordingRecoveryStore.recordings(in: writer), in: root)
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(RecordingRecoveryStore.recordings(in: root), restored)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.first)), Data([3]))
    }

    func testRetryExcludesCopiesAlreadyConfirmedInPhotos() {
        let saved = URL(fileURLWithPath: "/recovery/saved.mp4")
        let pending = URL(fileURLWithPath: "/recovery/pending.mp4")
        XCTAssertEqual(CameraManager.videosEligibleForRetry([saved, pending], alreadySaved: [saved]), [pending])
        XCTAssertTrue(CameraManager.videosEligibleForRetry([saved], alreadySaved: [saved]).isEmpty)
    }
    func testPreservingSameNamedVideosNeverOverwritesAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("A")
        let sourceB = root.appendingPathComponent("B")
        let recovery = root.appendingPathComponent("recovery")
        for folder in [sourceA, sourceB] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let first = sourceA.appendingPathComponent("take.mp4")
        let second = sourceB.appendingPathComponent("take.mp4")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let saved = RecordingRecoveryStore.preserve([first, second], in: recovery)
        XCTAssertEqual(saved.count, 2)
        XCTAssertNotEqual(saved[0], saved[1])
        XCTAssertEqual(try Data(contentsOf: saved[0]), Data([1]))
        XCTAssertEqual(try Data(contentsOf: saved[1]), Data([2]))
        XCTAssertEqual(RecordingRecoveryStore.preserve(saved, in: recovery), saved)
        XCTAssertEqual(RecordingRecoveryStore.recordings(in: recovery).count, 2)
    }

    func testFailedRecoveryMoveRetainsOriginalFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("take.mp4")
        let unavailableFolder = root.appendingPathComponent("not-a-directory")
        try Data([9]).write(to: original)
        try Data([0]).write(to: unavailableFolder)
        XCTAssertEqual(RecordingRecoveryStore.preserve([original], in: unavailableFolder), [original])
        XCTAssertEqual(try Data(contentsOf: original), Data([9]))
    }

    func testPartialSaveMessageReportsRealSavedAndRecoverableOutcomes() {
        let message = CameraManager.recordingFailureMessage(
            description: "编码器排空失败，本段未保存", savedCount: 1, pendingCount: 1)
        XCTAssertFalse(message.contains("本段未保存"))
        XCTAssertTrue(message.contains("1 段可用视频保存到相册"))
        XCTAssertTrue(message.contains("待保存视频"))
        let noSaved = CameraManager.recordingFailureMessage(
            description: "没有生成文件", savedCount: 0, pendingCount: 0)
        XCTAssertEqual(noSaved, "没有生成文件")
    }
}
