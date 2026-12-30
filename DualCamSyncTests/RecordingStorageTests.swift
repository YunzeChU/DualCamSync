import XCTest
import Observation
@testable import DualCamSync

final class RecordingStorageTests: XCTestCase {
    private func output(codec: String = "hvc1", fps: Int = 30,
                        explicit: Bool = true) -> RecordingStorageOutput {
        .init(width: 1920, height: 1080, fps: fps, codec: codec,
              videoBitRate: explicit ? 12_000_000 : nil, explicitBitRate: explicit,
              estimatedAudioBitRate: 128_000, audioWriteBudget: 16_000)
    }

    func testTwoFilesUseTwoBudgetsInsteadOfCameraCountForComposite() {
        let one = RecordingStorageProfile(outputs: [output()])
        let two = RecordingStorageProfile(outputs: [output(), output()])
        XCTAssertEqual(two.writeBudgetBytesPerSecond, one.writeBudgetBytesPerSecond * 2)
        XCTAssertEqual(two.estimatedBytesPerSecond, one.estimatedBytesPerSecond * 2)
        let free: Int64 = 10_000_000_000
        XCTAssertLessThan(RecordingStoragePolicy.assess(available: free, profile: two).remainingSeconds,
                          RecordingStoragePolicy.assess(available: free, profile: one).remainingSeconds)
    }

    func testActualCodecAndFrameRateChangeSafetyBudget() {
        let hd30 = output(explicit: false)
        let hd60 = output(fps: 60, explicit: false)
        let proRes = output(codec: "apch", explicit: false)
        let uhd = RecordingStorageOutput(width: 3840, height: 2160, fps: 30, codec: "hvc1",
                                        videoBitRate: nil, explicitBitRate: false,
                                        estimatedAudioBitRate: 128_000, audioWriteBudget: 16_000)
        XCTAssertGreaterThan(hd60.writeBudgetBytesPerSecond, hd30.writeBudgetBytesPerSecond)
        XCTAssertGreaterThan(uhd.writeBudgetBytesPerSecond, hd60.writeBudgetBytesPerSecond)
        XCTAssertGreaterThan(proRes.writeBudgetBytesPerSecond, hd60.writeBudgetBytesPerSecond)
    }

    func testStartAndStopThresholdBoundariesAndLongTakeMetadata() {
        let profile = RecordingStorageProfile(outputs: [output()])
        let threshold = RecordingStoragePolicy.assess(available: 0, profile: profile)
        XCTAssertFalse(RecordingStoragePolicy.assess(available: threshold.startRequirement - 1, profile: profile).canStart)
        XCTAssertTrue(RecordingStoragePolicy.assess(available: threshold.startRequirement, profile: profile).canStart)
        XCTAssertTrue(RecordingStoragePolicy.assess(available: threshold.safetyReserve, profile: profile).isCritical)
        XCTAssertFalse(RecordingStoragePolicy.assess(available: threshold.safetyReserve + 1, profile: profile).isCritical)
        let longTake = RecordingStoragePolicy.assess(available: 10_000_000_000, profile: profile,
                                                      elapsed: 200_000)
        XCTAssertGreaterThan(longTake.safetyReserve, threshold.safetyReserve)
    }

    func testInFlightPhotoImportReservesAdditionalBytes() {
        let plain = RecordingStorageProfile(outputs: [output()])
        let copying = RecordingStorageProfile(outputs: [output()], importReservation: 1_000_000_000)
        let a = RecordingStoragePolicy.assess(available: 5_000_000_000, profile: plain)
        let b = RecordingStoragePolicy.assess(available: 5_000_000_000, profile: copying)
        XCTAssertEqual(b.safetyReserve - a.safetyReserve, 1_000_000_000)
        XCTAssertFalse(RecordingStorageGuard.canImport(fileBytes: 1_000_000_000,
                                                       available: a.safetyReserve))
    }

    func testThreeFailedReadsWarnOnceWhileAValidReadResetsStreak() {
        let profile = RecordingStorageProfile(outputs: [output()])
        var state = RecordingStorageSession(token: 4)
        XCTAssertNil(state.warning(for: 4, available: nil, profile: profile, elapsed: 1))
        XCTAssertNil(state.warning(for: 4, available: nil, profile: profile, elapsed: 2))
        XCTAssertNil(state.warning(for: 4, available: 10_000_000_000, profile: profile, elapsed: 3))
        XCTAssertEqual(state.failures, 0)
        for tick in 4...5 {
            XCTAssertNil(state.warning(for: 4, available: nil, profile: profile, elapsed: Double(tick)))
        }
        XCTAssertNotNil(state.warning(for: 4, available: nil, profile: profile, elapsed: 6))
        XCTAssertNil(state.warning(for: 4, available: nil, profile: profile, elapsed: 7))
        XCTAssertNil(state.warning(for: 4, available: 10_000_000_000, profile: profile, elapsed: 8))
        XCTAssertFalse(state.warningShown)
        XCTAssertNotNil(state.warning(for: 4, available: 1, profile: profile, elapsed: 9))
    }

    func testImportChecksSeparateFilesAndSkipsEmptyFragments() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = RecordingStorageGuard(outputDirectory: root, capacityReader: { _ in
            256 * RecordingStoragePolicy.mib + 3
        })
        let urls = try [0, 5, 2, 3].map { count -> URL in
            let url = root.appendingPathComponent("\(count).mp4")
            try Data(repeating: 1, count: count).write(to: url)
            return url
        }
        XCTAssertEqual(urls.map { storage.canImport($0) }, [false, false, true, true])
    }

    func testPollerKeepsMonitoringAndReleasesOldImportBudget() {
        let storage = RecordingStorageGuard(capacityReader: { _ in 600_000_000 })
        let profile = RecordingStorageProfile(outputs: [output()], importReservation: 500_000_000)
        let warning = expectation(description: "alert without stopping")
        let recovered = expectation(description: "next sample without old import")
        storage.start(token: 2, profile: profile) { token, message in
            XCTAssertEqual(token, 2)
            XCTAssertTrue(message.contains("仍在录制"))
            warning.fulfill()
            storage.updateImportReservation(0)
            withObservationTracking {
                _ = storage.snapshot.isLow
            } onChange: {
                DispatchQueue.main.async { recovered.fulfill() }
            }
        }
        defer { storage.stop() }
        wait(for: [warning, recovered], timeout: 5)
        XCTAssertFalse(storage.snapshot.isLow)
    }

    func testLateTokenIgnoredAndLowCapacityWarnsOnlyOnce() {
        let profile = RecordingStorageProfile(outputs: [output()])
        var state = RecordingStorageSession(token: 10)
        XCTAssertNil(state.warning(for: 9, available: 0, profile: profile, elapsed: 1))
        XCTAssertFalse(state.warningShown)
        XCTAssertNotNil(state.warning(for: 10, available: 0, profile: profile, elapsed: 1))
        XCTAssertNil(state.warning(for: 10, available: 0, profile: profile, elapsed: 2))
    }

    func testCapacityFailureDeniesStartAndPublishesUnavailableInsteadOfZeroEstimate() {
        let guarder = RecordingStorageGuard(capacityReader: { _ in throw CocoaError(.fileReadUnknown) })
        XCTAssertNotNil(guarder.reasonToDenyStart(profile: .init(outputs: [output()])))
        XCTAssertTrue(guarder.snapshot.isLow)
        XCTAssertNil(guarder.snapshot.remainingSeconds)
        XCTAssertTrue(guarder.snapshot.hint.contains("无法检查"))
    }

    func testCapacityReaderReceivesActualRecordingDirectoryInsteadOfDocuments() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recording-volume")
        var observed: URL?
        let guarder = RecordingStorageGuard(outputDirectory: directory, capacityReader: { url in
            observed = url
            return 8_000_000_000
        })
        XCTAssertNil(guarder.reasonToDenyStart(profile: .init(outputs: [output()])))
        XCTAssertEqual(observed, directory.resolvingSymlinksInPath())
    }

    func testBackgroundStopInvalidatesAlreadyRunningRefresh() {
        let entered = expectation(description: "old capacity query started")
        let published = expectation(description: "new generation displayed")
        let gate = DispatchSemaphore(value: 0)
        var call = 0
        let guarder = RecordingStorageGuard(capacityReader: { _ in
            call += 1
            if call == 1 {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 1)
                return 0
            }
            return 8_000_000_000
        })
        withObservationTracking {
            _ = guarder.snapshot.availableBytes
        } onChange: {
            DispatchQueue.main.async { published.fulfill() }
        }
        let profile = RecordingStorageProfile(outputs: [output()])
        guarder.refresh(profile: profile)
        wait(for: [entered], timeout: 2)
        guarder.stop()
        guarder.refresh(profile: profile)
        gate.signal()
        wait(for: [published], timeout: 2)
        XCTAssertEqual(guarder.snapshot.availableBytes, 8_000_000_000)
        XCTAssertFalse(guarder.snapshot.isLow)
    }

    func testSaturatingBudgetDoesNotOverflowOrAdmitAnImpossibleStart() {
        let profile = RecordingStorageProfile(outputs: [output()], importReservation: Int64.max)
        let result = RecordingStoragePolicy.assess(available: 1_000_000_000, profile: profile)
        XCTAssertFalse(result.canStart)
        XCTAssertTrue(result.isCritical)
        XCTAssertEqual(RecordingStoragePolicy.boundedBytes(.infinity), Int64.max)
        XCTAssertTrue(RecordingStorageGuard.durationHint(59).contains("不足 1 分钟"))
    }
}
